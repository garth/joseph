defmodule Joseph.Harness.Copilot.Transcript do
  @moduledoc """
  Reads the event log GitHub Copilot CLI keeps for a session: its
  transcript.

  Copilot writes one JSON object to a line in
  `<COPILOT_HOME>/session-state/<session ID>/events.jsonl`. The session ID
  is the one the adapter chose at launch (`--session-id`) and the server
  keeps as the native session ID, so the file is found from that alone
  and no path from the agent or from a hook is ever followed.
  `<COPILOT_HOME>` is `COPILOT_HOME`, or `.copilot` in the home directory,
  unless `:home` under `config :joseph, Joseph.Harness.Copilot` names it.

  The format has a schema in the CLI's package
  (`schemas/session-events.schema.json`) but is not a documented
  interface. This is what Copilot CLI 1.0.108 writes, and what is read
  from it. Every line has a `type`, a `data` object and a `timestamp`:

    * `user.message`: what the agent was given, in `content`. One with no
      content is context Copilot adds itself, such as recalled memories,
      and is left out.
    * `assistant.message`: what the agent wrote, in `content`, with the
      `model` that wrote it. One that only calls tools has no content.
    * `tool.execution_start` (`toolCallId`, `toolName`, `arguments`) and
      `tool.execution_complete` (`toolCallId`, `success`, `result` or
      `error`).
    * `session.compaction_complete`: the conversation was compacted.
    * `session.error`: a turn that ended in an error, with `errorType`,
      `message` and sometimes `statusCode`.
    * `session.start` and `session.model_change`: the model and the
      reasoning effort in use.

  Every other line is bookkeeping and is skipped. A line that should hold
  an entry and cannot be read is counted and skipped.
  """

  alias Joseph.Sessions.Session
  alias Joseph.Transcript

  @markers [
    ~s("type":"user.message"),
    ~s("type":"assistant.message"),
    ~s("type":"tool.execution_start"),
    ~s("type":"tool.execution_complete"),
    ~s("type":"session.compaction_complete"),
    ~s("type":"session.error")
  ]

  @doc """
  The window of the session's log that `opts` asks for (see
  `Joseph.Transcript.new/1`), as `Joseph.Harness.ClaudeCode.Transcript.read/2`
  gives it.
  """
  def read(%Session{} = session, opts \\ []) do
    with {:ok, path} <- path(session) do
      state =
        path
        |> File.stream!()
        |> Enum.reduce(%{window: Transcript.new(opts), calls: %{}, skipped: 0}, &line/2)

      {:ok, state.window |> Transcript.finish() |> Map.put(:skipped, state.skipped)}
    end
  rescue
    File.Error -> {:error, :missing}
  end

  @doc """
  Where the session's log is: `{:ok, path}`, `{:error, :not_started}` for
  a session with no session ID, or `{:error, :missing}`.
  """
  def path(%Session{native_session_id: native_id}) do
    with true <- is_binary(native_id),
         {:ok, id} <- Ecto.UUID.cast(native_id) do
      path = Path.join([home(), "session-state", id, "events.jsonl"])
      if regular?(path), do: {:ok, path}, else: {:error, :missing}
    else
      _ -> {:error, :not_started}
    end
  end

  # A link could point anywhere, so only a plain file counts.
  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  @doc "Copilot's own folder: `COPILOT_HOME`, or `.copilot` in the home directory."
  def home do
    config = Application.get_env(:joseph, Joseph.Harness.Copilot, [])

    Keyword.get_lazy(config, :home, fn ->
      case System.get_env("COPILOT_HOME") do
        dir when dir in [nil, ""] -> Path.join(System.user_home!(), ".copilot")
        dir -> dir
      end
    end)
  end

  # How much of the end of a log is searched for the state of a turn.
  @tail 512 * 1024

  @doc """
  The model and effort in use, as a map with `:model` and `:effort` where
  the log names them: the last model change or start, and the model of a
  later reply.
  """
  def in_use(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> tail_lines()
      |> Enum.reduce(%{}, fn line, acc ->
        with true <-
               String.contains?(line, [
                 ~s("type":"session.start"),
                 ~s("type":"session.model_change"),
                 ~s("type":"session.resume"),
                 ~s("type":"assistant.message")
               ]),
             {:ok, %{"type" => type, "data" => %{} = data}} <- Jason.decode(line) do
          in_use(type, data, acc)
        else
          _ -> acc
        end
      end)
      |> Map.filter(fn {_key, value} -> is_binary(value) and value != "" end)
    else
      _ -> %{}
    end
  end

  defp in_use("session.model_change", data, acc) do
    acc
    |> put_text(:model, data["newModel"])
    |> Map.put(:effort, data["reasoningEffort"])
  end

  defp in_use(type, data, acc) when type in ["session.start", "session.resume"] do
    acc
    |> put_text(:model, data["selectedModel"])
    |> put_text(:effort, data["reasoningEffort"])
  end

  defp in_use("assistant.message", data, acc), do: put_text(acc, :model, data["model"])
  defp in_use(_type, _data, acc), do: acc

  defp put_text(acc, key, value) when is_binary(value) and value != "",
    do: Map.put(acc, key, value)

  defp put_text(acc, _key, _value), do: acc

  @doc """
  The text of the agent's last reply in the turn the user (or Joseph)
  began last, or `nil` when it wrote none.
  """
  def last_message(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> tail_lines()
      |> Enum.reduce(nil, fn line, acc ->
        with true <-
               String.contains?(line, [~s("type":"user.message"), ~s("type":"assistant.message")]),
             {:ok, %{"type" => type, "data" => %{} = data}} <- Jason.decode(line) do
          case {type, data["content"]} do
            {"user.message", content} when is_binary(content) and content != "" -> nil
            {"assistant.message", content} when is_binary(content) and content != "" -> content
            _ -> acc
          end
        else
          _ -> acc
        end
      end)
    else
      _ -> nil
    end
  end

  @doc """
  How the latest turn ended, as far as the log shows:
  `{:failed, %{error: kind, message: text}}` when it ended in an error,
  `:completed` when it ended otherwise, and `:pending` while it runs (or
  Copilot retries a request).
  """
  def turn_outcome(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> tail_lines()
      |> Enum.reduce(:pending, &outcome/2)
    else
      _ -> :pending
    end
  end

  defp outcome(line, acc) do
    with true <-
           String.contains?(line, [
             ~s("type":"user.message"),
             ~s("type":"assistant.turn_start"),
             ~s("type":"session.error"),
             ~s("hookType":"agentStop")
           ]),
         {:ok, %{"type" => type, "data" => %{} = data}} <- Jason.decode(line) do
      case type do
        "user.message" -> if data["content"] in [nil, ""], do: acc, else: :pending
        "assistant.turn_start" -> :pending
        "session.error" -> {:failed, failure(data)}
        "hook.start" -> if data["hookType"] == "agentStop", do: :completed, else: acc
        _ -> acc
      end
    else
      _ -> acc
    end
  end

  @doc """
  The kind of error a `session.error` says, in the words `Joseph.Usage`
  knows for a limit (`rate_limit`, `usage_limit_exceeded`) where it is one,
  and Copilot's own `errorType` otherwise, with its message.
  """
  def failure(%{} = data) do
    %{error: error_kind(data), message: data["message"]}
  end

  defp error_kind(data) do
    words =
      [data["errorType"], data["errorCode"], data["providerErrorType"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
      |> String.downcase()

    message = String.downcase(data["message"] || "")

    cond do
      data["statusCode"] == 429 or words =~ "rate" or message =~ "rate limit" ->
        "rate_limit"

      words =~ "quota" or message =~ ~r/quota|plan: 100%|out of (ai )?credits/ ->
        "usage_limit_exceeded"

      is_binary(data["errorType"]) ->
        data["errorType"]

      true ->
        nil
    end
  end

  defp tail_lines(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, max(size - @tail, 0), @tail) do
          {:ok, tail} when is_binary(tail) ->
            lines = String.split(tail, "\n", trim: true)
            # The first line of a tail that starts mid-file is cut.
            if size > @tail, do: Enum.drop(lines, 1), else: lines

          _ ->
            []
        end
      after
        File.close(file)
      end
    else
      _ -> []
    end
  end

  defp line(line, state) do
    if String.contains?(line, @markers) do
      case Jason.decode(line, strings: :copy) do
        {:ok, %{"type" => type, "data" => %{} = data} = entry} ->
          entry(type, data, entry["timestamp"], state)

        _ ->
          %{state | skipped: state.skipped + 1}
      end
    else
      state
    end
  end

  defp entry("user.message", data, at, state) do
    text = text(data["content"])
    if String.trim(text) == "", do: state, else: add(state, %{kind: "input", at: at, text: text})
  end

  defp entry("assistant.message", data, at, state) do
    text = text(data["content"])
    if String.trim(text) == "", do: state, else: add(state, %{kind: "said", at: at, text: text})
  end

  defp entry("tool.execution_start", data, at, state) do
    name = data["toolName"]

    calls =
      if is_binary(data["toolCallId"]),
        do: Map.put(state.calls, data["toolCallId"], {name, Transcript.next(state.window)}),
        else: state.calls

    add(%{state | calls: calls}, %{
      kind: "tool_call",
      at: at,
      tool: name,
      text: input(data["arguments"])
    })
  end

  defp entry("tool.execution_complete", data, at, state) do
    {tool, call} = Map.get(state.calls, data["toolCallId"], {nil, nil})
    error = data["success"] == false

    text =
      if error,
        do: text(get_in(data, ["error", "message"]) || data["error"]),
        else: text(data["result"])

    add(state, %{kind: "tool_result", at: at, tool: tool, call: call, error: error, text: text})
  end

  defp entry("session.compaction_complete", data, at, state) do
    add(state, %{kind: "compacted", at: at, text: text(data["summary"] || data["summaryContent"])})
  end

  defp entry("session.error", data, at, state) do
    add(state, %{kind: "turn_ended", at: at, text: "The turn failed: #{data["message"]}"})
  end

  defp entry(_type, _data, _at, state), do: state

  defp add(state, entry) do
    entry = for {key, value} <- entry, value not in [nil, false], into: %{}, do: {key, value}
    %{state | window: Transcript.add(state.window, Map.put_new(entry, :text, ""))}
  end

  # What a message or a tool's result holds, as text. Pictures and other
  # things that are not text are named and left out.
  defp text(text) when is_binary(text), do: text

  defp text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"text" => text} when is_binary(text) -> text
      %{"type" => type} when is_binary(type) -> "[#{type}]"
      text when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp text(%{"content" => content}), do: text(content)
  defp text(nil), do: ""
  defp text(other), do: Jason.encode!(other)

  # A tool's arguments with one to a line.
  defp input(%{} = input) do
    input
    |> Enum.sort()
    |> Enum.map_join("\n", fn
      {key, value} when is_binary(value) -> "#{key}: #{value}"
      {key, value} -> "#{key}: #{Jason.encode!(value)}"
    end)
  end

  defp input(nil), do: ""
  defp input(other) when is_binary(other), do: other
  defp input(other), do: Jason.encode!(other)
end
