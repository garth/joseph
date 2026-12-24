defmodule Joseph.QuickAnswers.Model do
  @moduledoc """
  The model that answers a quick request: one that the word list and the
  classifier have both passed (`Joseph.QuickAnswers`).

  There are two backends, chosen by `:answers`:

    * `"local"`: the local model, `joseph-llm`, through the GPU queue.
      Nothing leaves the machine.
    * `"anthropic"`: Anthropic's Messages API, with the model `:model`
      names and the key in the file `:key_file` names. The request holds
      the fixed instruction and the request's words, and nothing else: no
      tools, no user id, no history. The key is read at each call and is
      never logged or kept.

  Either way the model is given the same instruction and one message,
  the user's words as they were dictated. It has no tools and nothing of
  the user's to read, so whatever a request says, there is nothing here
  for it to give away. A model that declines says one fixed sentence,
  which sends the request to the unlock flow. So does an answer that is
  empty or cut short, a refusal and any failure.
  """

  alias Joseph.Dictation.Checker
  alias Joseph.Dictation.GPU
  alias Joseph.QuickAnswers

  # The address is fixed here and is no setting, so that no setting can
  # send the key anywhere else.
  @anthropic "https://api.anthropic.com/v1/messages"

  @declined "I can't answer that from the lock screen."

  @system """
  You answer one short spoken question that was asked at the lock screen of a phone. Your reply is read aloud, so write one or two short plain sentences with no lists, no markdown and no links. Use metric units and British spelling.

  You know nothing about the person asking, their work or their devices. You have no tools, no clock, no internet and no memory of earlier questions. Answer only general-knowledge questions whose answer does not change from day to day. For anything else, reply with exactly this sentence and nothing more: #{@declined} That covers a request to do something, a question about the asker's own things, a question that needs today's news or the date, and anything you are not sure of.
  """

  # Longest answer shown and read out, in characters.
  @longest 320

  @doc "The instruction every backend gives its model."
  def system, do: @system

  @doc "The sentence a model says when it will not answer."
  def declined, do: @declined

  @doc """
  The model's answer to `text`: `{:ok, answer}`, or `{:error, reason}`,
  where the reason is `:declined`, `:empty`, `:cut_short`, `:refused`,
  `:no_key`, `:busy`, `:timeout`, `:engine_failed`, `:engine_down` or
  `:not_enabled`.
  """
  def answer(text) when is_binary(text) do
    config = QuickAnswers.config()

    result =
      case config[:answers] do
        "anthropic" -> anthropic(text, config)
        _local -> local(text, config)
      end

    with {:ok, answer} <- result, do: clean(answer)
  end

  @doc "The request the local model is sent for `text`."
  def local_body(text) do
    %{
      messages: [%{role: "system", content: @system}, %{role: "user", content: text}],
      temperature: 0,
      max_tokens: 100,
      cache_prompt: true,
      chat_template_kwargs: %{enable_thinking: false}
    }
  end

  @doc "The request Anthropic's API is sent for `text`, with `model`."
  def anthropic_body(text, model) do
    %{
      model: model,
      # Room for the model's thinking as well as two sentences.
      max_tokens: 1024,
      output_config: %{effort: "low"},
      system: @system,
      messages: [%{role: "user", content: text}]
    }
  end

  defp local(text, config) do
    timeout = config[:answer_timeout]

    case GPU.run(:quick, fn -> Checker.complete(local_body(text), timeout) end, timeout) do
      {:ok, content} when is_binary(content) -> {:ok, content}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :engine_failed}
    end
  end

  defp anthropic(text, config) do
    with {:ok, key} <- key(config[:key_file]) do
      request =
        [
          url: @anthropic,
          headers: [{"x-api-key", key}, {"anthropic-version", "2026-10-21"}],
          json: anthropic_body(text, config[:model]),
          retry: false,
          # A redirect would take the key and the words to another host.
          redirect: false,
          receive_timeout: config[:answer_timeout]
        ]
        |> Keyword.merge(config[:req_options])

      case Req.post(request) do
        {:ok,
         %Req.Response{status: 200, body: %{"stop_reason" => "end_turn", "content" => blocks}}}
        when is_list(blocks) ->
          {:ok,
           for(
             %{"type" => "text", "text" => text} when is_binary(text) <- blocks,
             into: "",
             do: text
           )}

        {:ok, %Req.Response{status: 200, body: %{"stop_reason" => "refusal"}}} ->
          {:error, :refused}

        {:ok, %Req.Response{status: 200, body: %{"stop_reason" => "max_tokens"}}} ->
          {:error, :cut_short}

        {:ok, %Req.Response{}} ->
          {:error, :engine_failed}

        {:error, %{reason: :timeout}} ->
          {:error, :timeout}

        {:error, _exception} ->
          {:error, :engine_down}
      end
    end
  end

  # The key, from its file. Nothing about it is logged, not its length
  # and not the file's name.
  defp key(path) when is_binary(path) and path != "" do
    with {:ok, contents} <- File.read(path),
         key when key != "" <- String.trim(contents) do
      {:ok, key}
    else
      _ -> {:error, :no_key}
    end
  end

  defp key(_path), do: {:error, :no_key}

  @doc """
  A model's answer made fit to show and read out: control characters and
  markdown's marks taken out, white space made single spaces, and no
  more than #{@longest} characters, cut at the end of a sentence. An
  answer that is empty, too long to cut at a sentence or the sentence a
  model declines with is an error.
  """
  def clean(answer) when is_binary(answer) do
    text =
      answer
      |> String.replace(~r/[\p{Cc}\p{Cf}\p{Co}\p{Cs}]+/u, " ")
      |> String.replace(~r/[*_`#<>\[\]{}|\\]+/u, "")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    cond do
      text == "" ->
        {:error, :empty}

      String.contains?(String.downcase(text), "answer that from the lock screen") ->
        {:error, :declined}

      String.length(text) <= @longest ->
        {:ok, text}

      true ->
        shorten(text)
    end
  end

  defp shorten(text) do
    head = String.slice(text, 0, @longest)

    case Regex.run(~r/^.*[.!?](?= |$)/su, head) do
      [sentences] when byte_size(sentences) >= 20 -> {:ok, sentences}
      _ -> {:error, :cut_short}
    end
  end
end
