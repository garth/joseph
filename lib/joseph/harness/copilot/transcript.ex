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
  A session in the sandbox (`Joseph.Sandbox`) has its Copilot folder in
  its own home, which the task can write to: its log is read only when it
  is a plain file whose real path is inside that home.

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
    * `permission.requested` (`requestId`, and `promptRequest`, what the
      prompt on the screen asks) and `permission.completed` (`requestId`):
      a permission Copilot waits on, and its answer.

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
  def path(%Session{native_session_id: native_id} = session) do
    with true <- is_binary(native_id),
         {:ok, id} <- Ecto.UUID.cast(native_id) do
      path = Path.join([home(session), "session-state", id, "events.jsonl"])
      if own?(session, path), do: {:ok, path}, else: {:error, :missing}
    else
      _ -> {:error, :not_started}
    end
  end

  defp home(%Session{sandbox: true, id: id}), do: Path.join(Joseph.Sandbox.home(id), ".copilot")
  defp home(%Session{}), do: home()

  # A sandboxed task can make a link at any place in its home.
  defp own?(%Session{sandbox: true, id: id}, path),
    do: regular?(path) and Joseph.Sandbox.inside_home?(id, path)

  defp own?(%Session{}, path), do: regular?(path)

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

  # How much of the end of a log is read for the model in use.
  @tail 512 * 1024

  # How much of a log is read back, at most, for the last reply of a turn
  # or the state of one, and how much at a time.
  @scan_limit 64 * 1024 * 1024
  @chunk 256 * 1024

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
  The permission requests the session's log shows Copilot waiting on,
  oldest first: each `permission.requested` written since the session
  last started or resumed that no `permission.completed` has settled. Each
  is a map of `"id"` (its `requestId`) and `"prompt"` (its `promptRequest`,
  what the prompt asks: a `kind` such as `path` or `commands`, with
  `paths` and `accessKind`, or `fullCommandText` and `intention`).

  The whole log is read, since a request still waiting can be anywhere in
  it, so `{:error, reason}` comes back for a log that cannot be read whole:
  none yet (`:not_started`, `:missing`), or one larger than
  #{div(@scan_limit, 1024 * 1024)} MiB (`:too_large`). A line that cannot
  be read, such as one still being written, is skipped. The lines are read
  as JSON, so text a tool wrote into the log cannot pass for an entry.
  """
  def pending_permissions(%Session{} = session) do
    with {:ok, path} <- path(session),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         true <- size <= @scan_limit || {:error, :too_large} do
      pending =
        path
        |> File.stream!()
        |> Enum.reduce([], fn line, pending ->
          if String.contains?(line, ["permission.", "session.start", "session.resume"]),
            do: permission_entry(line, pending),
            else: pending
        end)

      {:ok, Enum.reverse(pending)}
    end
  rescue
    File.Error -> {:error, :missing}
  end

  # The requests still waiting, newest first, after one line of the log.
  defp permission_entry(line, pending) do
    case Jason.decode(line) do
      {:ok, %{"type" => type}} when type in ["session.start", "session.resume"] ->
        []

      {:ok, %{"type" => "permission.requested", "data" => %{"requestId" => id} = data}}
      when is_binary(id) ->
        prompt = if is_map(data["promptRequest"]), do: data["promptRequest"], else: %{}
        [%{"id" => id, "prompt" => prompt} | Enum.reject(pending, &(&1["id"] == id))]

      {:ok, %{"type" => "permission.completed", "data" => %{"requestId" => id}}}
      when is_binary(id) ->
        Enum.reject(pending, &(&1["id"] == id))

      _ ->
        pending
    end
  end

  @doc """
  The text of the agent's last reply in the turn the user (or Joseph)
  began last, or `nil` when it wrote none.

  The log is read backwards from its end until that turn's first message,
  so a reply is found however much the turn wrote after it, up to
  `@scan_limit` bytes of log.
  """
  def last_message(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> reverse_lines(@scan_limit)
      |> Enum.find_value(fn line ->
        with true <-
               String.contains?(line, [~s("type":"user.message"), ~s("type":"assistant.message")]),
             {:ok, %{"type" => type, "data" => %{} = data}} <- Jason.decode(line) do
          case {type, data["content"]} do
            {"user.message", content} when is_binary(content) and content != "" ->
              {:found, nil}

            {"assistant.message", content} when is_binary(content) and content != "" ->
              {:found, content}

            _ ->
              nil
          end
        else
          _ -> nil
        end
      end)
      |> case do
        {:found, content} -> content
        nil -> nil
      end
    else
      _ -> nil
    end
  end

  @doc """
  How the latest turn ended, as far as the log shows:
  `{:failed, %{error: kind, message: text, at: at, since: since}}` when it
  ended in an error, `:completed` when it ended otherwise, and `:pending`
  while it runs (or Copilot retries a request). `at` is when the log
  wrote the error, and `since` when the turn before it ended (each a
  `DateTime`, or `nil` when the log does not say): a request made before
  `since` was in an earlier turn.
  """
  def turn_outcome(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> reverse_lines(@scan_limit)
      |> Stream.map(&marker/1)
      |> Stream.reject(&is_nil/1)
      |> Enum.reduce_while(:pending, fn
        {:start, _at}, :pending ->
          {:halt, :pending}

        {:stop, _at}, :pending ->
          {:halt, :completed}

        {:error, at, data}, :pending ->
          {:cont, {:failed, failure(data) |> Map.put(:at, at) |> Map.put(:since, nil)}}

        {:start, _at}, failed ->
          {:cont, failed}

        {_end, at, _data}, {:failed, failure} ->
          {:halt, {:failed, %{failure | since: at}}}

        {:stop, at}, {:failed, failure} ->
          {:halt, {:failed, %{failure | since: at}}}
      end)
    else
      _ -> :pending
    end
  end

  # What a line of the log says about where a turn begins or ends.
  defp marker(line) do
    with true <-
           String.contains?(line, [
             ~s("type":"user.message"),
             ~s("type":"assistant.turn_start"),
             ~s("type":"session.error"),
             ~s("hookType":"agentStop")
           ]),
         {:ok, %{"type" => type, "data" => %{} = data} = entry} <- Jason.decode(line) do
      at = timestamp(entry["timestamp"])

      case type do
        "user.message" -> if data["content"] in [nil, ""], do: nil, else: {:start, at}
        "assistant.turn_start" -> {:start, at}
        "session.error" -> {:error, at, data}
        "hook.start" -> if data["hookType"] == "agentStop", do: {:stop, at}
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp timestamp(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp timestamp(_text), do: nil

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

  defp tail_lines(path), do: path |> reverse_lines(@tail) |> Enum.reverse()

  @doc """
  The whole lines of the file at `path`, last first, read backwards from
  its end in chunks, until `limit` bytes have been read. A line cut by
  the limit is left out.
  """
  def reverse_lines(path, limit) do
    # The part of a line already read, which began before what was read,
    # is kept as its pieces in the file's order and joined once the line
    # is whole, so a long line is copied once, not again at each chunk.
    Stream.resource(
      fn ->
        case File.open(path, [:read, :binary]) do
          {:ok, file} ->
            {:ok, %File.Stat{size: size}} = File.stat(path)
            {file, size, [], limit}

          {:error, _reason} ->
            nil
        end
      end,
      fn
        nil ->
          {:halt, nil}

        {_file, _pos, _carry, :done} = state ->
          {:halt, state}

        {file, 0, carry, _left} ->
          {lines(carry), {file, 0, [], :done}}

        {file, pos, carry, left} = state ->
          size = Enum.min([@chunk, pos, left])
          start = pos - size

          case :file.pread(file, start, size) do
            {:ok, data} when is_binary(data) ->
              {first, emit} = split_chunk(data, carry)

              cond do
                start == 0 ->
                  {emit ++ lines(first), {file, 0, [], :done}}

                # The limit is reached: the first piece is a whole line only
                # when a line ended just before it.
                left - size <= 0 ->
                  whole =
                    if :file.pread(file, start - 1, 1) == {:ok, "\n"}, do: lines(first), else: []

                  {emit ++ whole, {file, start, [], :done}}

                true ->
                  {emit, {file, start, first, left - size}}
              end

            _ ->
              {:halt, state}
          end
      end,
      fn
        {file, _pos, _carry, _left} -> File.close(file)
        nil -> :ok
      end
    )
  end

  # Splits a chunk read before `carry` (the pieces of the line it ends):
  # `{first, lines}`, where `first` is the pieces of the line the chunk
  # begins in the middle of, and `lines` the whole lines it holds, last
  # first, without empty ones. Only the chunk is searched.
  defp split_chunk(data, carry) do
    case :binary.matches(data, "\n") do
      [] ->
        {[data | carry], []}

      newlines ->
        {first_at, _} = hd(newlines)
        {last_at, _} = List.last(newlines)
        last = binary_part(data, last_at + 1, byte_size(data) - last_at - 1)
        ended = IO.iodata_to_binary([last | carry])

        middle =
          data
          |> binary_part(first_at + 1, max(last_at - first_at - 1, 0))
          |> String.split("\n")

        middle = if last_at == first_at, do: [], else: middle

        lines = [ended | Enum.reverse(middle)] |> Enum.reject(&(&1 == ""))
        {[binary_part(data, 0, first_at)], lines}
    end
  end

  defp lines(pieces) when is_list(pieces), do: pieces |> IO.iodata_to_binary() |> lines()
  defp lines(""), do: []
  defp lines(line), do: [line]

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
      text: input(data["arguments"]),
      arguments: arguments(data["arguments"])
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

  # A tool's arguments with one to a line. Arguments given as a JSON
  # string are read as the object they hold, as Codex gives them.
  defp input(%{} = input), do: Transcript.arguments(input)

  defp input(nil), do: ""

  defp input(other) when is_binary(other) do
    case Jason.decode(other) do
      {:ok, %{} = arguments} -> input(arguments)
      _ -> other
    end
  end

  defp input(other), do: Jason.encode!(other)

  # The arguments as an object, which `Joseph.Transcript.present/2` masks
  # as data before it makes their lines.
  defp arguments(%{} = arguments), do: arguments

  defp arguments(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = arguments} -> arguments
      _ -> nil
    end
  end

  defp arguments(_other), do: nil
end
