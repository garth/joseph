defmodule Joseph.Topics.Classifier do
  @moduledoc """
  The quick guess at the topic of a message from the user, made straight
  after it is sent (phase 3 of `docs/topic-filter-plan.md`). It never holds
  the message up: it runs in a task of its own, and what it finds is a
  `topic_guessed` event in Joseph's log a moment later.

  The guess does two things. For a message sent under All topics it files
  the message (`classifier`, the weakest source but `default`), so that it
  shows in a topic view before Joseph has answered; Joseph's answer then
  replaces it. For a message sent while a topic was in view, which is
  filed under that topic already, it is one of the two signals of the
  drift check: the dashboard asks the user whether the message belongs to
  another topic when the guess names one, or none of them, with
  `sure: true`. The other signal is Joseph's answer filing the message
  elsewhere.

  The backend is `backend/0`: `"local"`, the local model of dictation's
  correction pass (`JOSEPH_LLM_URL`, through the GPU queue at the
  priority of the correction pass's checks), whose answer a JSON schema
  holds to one of the conversation's topic names or `none`; `"words"`, a
  match of the topic names among the message's words; or `"off"`.
  `JOSEPH_TOPIC_CLASSIFIER` chooses (`config :joseph, :topic_classifier`);
  without it, `local` when the local model is configured and `words`
  otherwise. A local model that fails or takes longer than `timeout/0`
  falls back to the word match. A message of fewer than `min_words/0`
  words is not guessed at.
  """

  require Logger

  alias Joseph.Dictation
  alias Joseph.Dictation.{Checker, GPU}
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Topics

  import Ecto.Query

  @min_words 4
  # Measured on 13 December 2026 against joseph-llm (Qwen3.5-4B) on the
  # Radeon 680M: about 6 s for an answer. The guess is late by design, so
  # it may take its time.
  @timeout 15_000

  @doc "The fewest words a message needs to be guessed at."
  def min_words, do: @min_words

  @doc "How long the local model has before the word match stands in."
  def timeout, do: Application.get_env(:joseph, :topic_classifier_timeout, @timeout)

  @doc "The backend in effect: `\"local\"`, `\"words\"` or `\"off\"`."
  def backend do
    case Application.get_env(:joseph, :topic_classifier) do
      value when value in ["local", "words", "off"] -> value
      _ -> if local?(), do: "local", else: "words"
    end
  end

  defp local? do
    url = Dictation.config()[:llm_url]
    is_binary(url) and url != ""
  end

  @doc "Whether `text` has enough words to be guessed at."
  def enough_words?(text) when is_binary(text), do: length(String.split(text)) >= @min_words
  def enough_words?(_text), do: false

  @doc """
  Guesses, in a task of its own, at the topic of the user's message that
  is input number `input_seq` of Joseph's session `session_id`. Returns
  `:ok` at once.
  """
  def start(session_id, input_seq) do
    if backend() != "off" do
      Task.Supervisor.start_child(Joseph.Topics.TaskSupervisor, fn ->
        run(session_id, input_seq)
      end)
    end

    :ok
  end

  @doc """
  Guesses at the topic of input number `input_seq` and writes what it
  found as a `topic_guessed` event: `seq` (the message's event), `topics`
  (the name guessed, or none for a message that fits none of the
  conversation's topics), `sure`, `in_view` (the topic it was sent in, if
  any) and `by` (the backend). Returns `{:ok, event}`, or `:skipped` when
  there is nothing to guess at or the guess said nothing.
  """
  def run(session_id, input_seq) do
    with %Event{} = event <- message(session_id, input_seq),
         false <- guessed?(session_id, event.seq),
         text = event.payload["text"] || event.payload["body"],
         true <- enough_words?(text),
         topics = Topics.list(session_id),
         true <- topics != [],
         names = Enum.map(topics, & &1.name),
         in_view = event.payload["topic"],
         {by, {topics, sure}} <-
           guess(text, names, in_view, latest(session_id, topics, event.seq)),
         {:ok, written} <-
           Sessions.append_event(session_id, %{
             type: "topic_guessed",
             payload: %{
               seq: event.seq,
               topics: topics,
               sure: sure,
               in_view: in_view,
               by: by
             }
           }) do
      {:ok, written}
    else
      _ -> :skipped
    end
  end

  defp message(session_id, input_seq) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user" and
            fragment("json_extract(?, '$.input_seq')", e.payload) == ^input_seq and
            is_nil(fragment("json_extract(?, '$.reaction')", e.payload)),
        limit: 1
    )
  end

  # A message sent again with the same idempotency key is guessed at once.
  defp guessed?(session_id, seq) do
    Repo.exists?(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "topic_guessed" and
            fragment("json_extract(?, '$.seq')", e.payload) == ^seq
    )
  end

  # The start of the latest message under each topic before this one, by
  # name, which tells the model what the topic is about: a name alone was
  # too little for it, and it answered none to most messages.
  defp latest(session_id, topics, seq) do
    seqs = for %{last_seq: last} <- topics, is_integer(last), last != seq, do: last

    texts =
      Repo.all(
        from e in Event,
          where: e.session_id == ^session_id and e.seq in ^seqs,
          select: {e.seq, e.payload}
      )
      |> Map.new(fn {seq, payload} ->
        text = payload["message"] || payload["text"] || payload["body"] || ""
        {seq, text |> String.split() |> Enum.join(" ") |> String.slice(0, 160)}
      end)

    Map.new(topics, &{&1.name, Map.get(texts, &1.last_seq, "")})
  end

  # `{by, {topics, sure}}`, or nil when there is no guess.
  defp guess(text, names, in_view, latest) do
    case backend() do
      "local" ->
        case local(text, names, in_view, latest) do
          {:ok, guess} ->
            {"local", guess}

          {:error, _reason} ->
            with {_, _} = guess <- words(text, names, in_view), do: {"words", guess}
        end

      "words" ->
        with {_, _} = guess <- words(text, names, in_view), do: {"words", guess}

      _off ->
        nil
    end
  end

  @doc """
  The word match: `{[name], true}` when the message names one topic of
  `names` (the one in view first), or `nil` when it names none or several.
  A name counts when all its words are in the message, whole and in order,
  without regard to case.
  """
  def words(text, names, in_view \\ nil) do
    folded = " " <> fold(text) <> " "
    named = Enum.filter(names, &String.contains?(folded, " " <> fold(&1) <> " "))

    cond do
      in_view && Enum.any?(named, &(Topics.key(&1) == Topics.key(in_view))) -> {[in_view], true}
      match?([_], named) -> {named, true}
      true -> nil
    end
  end

  defp fold(text) do
    text
    |> Topics.key()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.trim()
  end

  @system "Classify a chat message into one of the listed topics. Each topic has a name and " <>
            "the last thing said about it. Answer with the topic the message is about. Answer " <>
            "none only if the message is clearly about something no topic covers. If the " <>
            "message is a short reply with no subject of its own, answer the topic being read. " <>
            "sure is true when the message plainly matches. Reply with JSON only."

  @doc false
  # Public for trying the prompt by hand against a real model.
  def local(text, names, in_view, latest) do
    user =
      "Topics:\n" <>
        Enum.map_join(names, "\n", &"- #{&1}: #{Map.get(latest, &1, "")}") <>
        "\nTopic being read: #{in_view || "none"}\n" <>
        "Message: #{String.slice(text, 0, 1_000)}"

    schema = %{
      type: "object",
      properties: %{
        topic: %{type: "string", enum: names ++ ["none"]},
        sure: %{type: "boolean"}
      },
      required: ["topic", "sure"]
    }

    body = %{
      messages: [%{role: "system", content: @system}, %{role: "user", content: user}],
      temperature: 0,
      max_tokens: 40,
      cache_prompt: true,
      chat_template_kwargs: %{enable_thinking: false},
      response_format: %{type: "json_schema", json_schema: %{schema: schema}}
    }

    case GPU.run(:check, fn -> Checker.complete(body, timeout()) end, timeout()) do
      {:ok, content} -> answer(content, names)
      {:error, reason} -> local_failed(reason)
    end
  end

  defp answer(content, names) do
    case JSON.decode(content) do
      {:ok, %{"topic" => "none", "sure" => sure}} when is_boolean(sure) ->
        {:ok, {[], sure}}

      {:ok, %{"topic" => topic, "sure" => sure}} when is_boolean(sure) ->
        if topic in names, do: {:ok, {[topic], sure}}, else: {:error, :bad_answer}

      _ ->
        {:error, :bad_answer}
    end
  end

  defp local_failed(:nan) do
    Checker.restart()
    {:error, :nan}
  end

  defp local_failed(reason) do
    Logger.info("Topics: the local model gave no guess (#{inspect(reason)})")
    {:error, reason}
  end
end
