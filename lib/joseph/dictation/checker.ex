defmodule Joseph.Dictation.Checker do
  @moduledoc """
  The local model's part in the correction pass: for each doubtful match
  the glossary matcher found, it answers whether the speaker most likely
  said the glossary term. It runs under `llama-server` on loopback
  (`joseph-llm.service`), and a JSON schema holds its answer to exactly
  one true or false for each candidate, so it cannot change any other
  word or propose one of its own.

  Its answer is untrusted all the same: anything but a list of booleans
  of the right length counts as no answer, and the matcher's sure fixes
  stand alone. That includes the "GGGG…" a Vulkan driver sometimes makes
  of a model, which `llama-server` reports as a grammar error. A server in
  that state stays so until it restarts, so the checker then asks for a
  restart, at most once in two minutes, through
  `Joseph.Dictation.request_restart/1`.
  """

  require Logger

  alias Joseph.Dictation

  @system "You check a speech-to-text transcript. For each numbered candidate, decide whether the speaker " <>
            "most likely said the glossary term and the transcript misheard it (true), or whether the " <>
            "transcript's own words are what the speaker meant (false). Use the sentence's meaning and the " <>
            "recent conversation. Answer false when the ordinary word makes sense where it stands. " <>
            ~s(Reply with JSON only: {"answers": [true or false, ...]} in candidate order.)

  @doc """
  Asks the model about `candidates` (`%{from: words, to: term}`) in
  `transcript`. `glossary` is the list of terms and `recent` a few recent
  messages, which help it judge. Returns `{:ok, [boolean]}`, one for each
  candidate, or `{:error, reason}`.
  """
  def check(transcript, candidates, glossary, recent \\ []) do
    lines =
      candidates
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {c, i} -> ~s(#{i}. #{quoted(c.from)} -> #{quoted(c.to)}) end)

    user =
      "Glossary: #{Enum.map_join(glossary, ", ", &quoted/1)}\n" <>
        "Recent conversation: #{Enum.map_join(recent, " / ", &quoted/1)}\n" <>
        "Transcript: #{quoted(transcript)}\nCandidates:\n#{lines}"

    count = length(candidates)

    schema = %{
      type: "object",
      properties: %{
        answers: %{type: "array", items: %{type: "boolean"}, minItems: count, maxItems: count}
      },
      required: ["answers"]
    }

    body = %{
      messages: [%{role: "system", content: @system}, %{role: "user", content: user}],
      temperature: 0,
      max_tokens: 10 + 6 * count,
      cache_prompt: true,
      chat_template_kwargs: %{enable_thinking: false},
      response_format: %{type: "json_schema", json_schema: %{schema: schema}}
    }

    with {:ok, content} <- complete_or_retry(body),
         {:ok, %{"answers" => answers}} when is_list(answers) <- JSON.decode(content),
         true <- length(answers) == count and Enum.all?(answers, &is_boolean/1) do
      {:ok, answers}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :bad_answer}
    end
  end

  # `text` in double quotes, with the quotes and backslashes inside it
  # escaped and line breaks made spaces, so that a word cannot end the
  # quotation and pass for an instruction.
  defp quoted(text) do
    escaped =
      text
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace(~r/\R/u, " ")

    ~s("#{escaped}")
  end

  defp complete_or_retry(body) do
    case complete(body, 30_000) do
      {:error, :nan} ->
        restart()
        {:error, :nan}

      result ->
        result
    end
  end

  @doc """
  Asks for `joseph-llm` to be restarted (`Joseph.Dictation.request_restart/1`),
  unless that was asked in the last two minutes. Returns whether it asked.
  """
  def restart do
    asked = Dictation.request_restart(:llm)

    if asked,
      do: Logger.warning("Dictation: the local model gives NaN; asking for joseph-llm to restart")

    asked
  end

  @doc """
  Sends the model a request of one token, so that `llama-server` loads it
  again if it slept. The microphone opening calls this, so the reload
  happens while the user speaks.
  """
  def wake do
    body = %{messages: [%{role: "user", content: "ok"}], max_tokens: 1}

    case complete(body, 30_000) do
      {:ok, _content} -> :ok
      error -> error
    end
  end

  @doc """
  `wake/0`, unless it was called in the last minute: the model has not
  gone back to sleep since.
  """
  def wake_now do
    now = System.monotonic_time(:second)
    last = :persistent_term.get({__MODULE__, :woken}, nil)

    if last == nil or now - last >= 60 do
      :persistent_term.put({__MODULE__, :woken}, now)
      wake()
    else
      :ok
    end
  end

  @doc """
  Sends `body`, a chat completion request, to the local model and returns
  `{:ok, content}` or `{:error, reason}` (`:nan`, `:engine_failed`,
  `:engine_down`, `:not_enabled`).
  """
  def complete(body, timeout) do
    config = Dictation.config()

    case config[:llm_url] do
      url when is_binary(url) and url != "" ->
        request =
          [
            url: String.trim_trailing(url, "/") <> "/v1/chat/completions",
            json: body,
            retry: false,
            receive_timeout: timeout
          ]
          |> Keyword.merge(config[:req_options])

        case Req.post(request) do
          {:ok,
           %Req.Response{
             status: 200,
             body: %{"choices" => [%{"message" => %{"content" => content}} | _]}
           }}
          when is_binary(content) ->
            {:ok, content}

          # NaN from the GPU, which the schema refused.
          {:ok,
           %Req.Response{
             status: 500,
             body: %{
               "error" => %{"message" => "got exception: Unexpected empty grammar stack" <> _}
             }
           }} ->
            {:error, :nan}

          {:ok, %Req.Response{}} ->
            {:error, :engine_failed}

          {:error, _exception} ->
            {:error, :engine_down}
        end

      _none ->
        {:error, :not_enabled}
    end
  end
end
