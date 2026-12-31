defmodule Joseph.Harness.OpenCode.Transcript do
  @moduledoc """
  Reads an OpenCode session's transcript.

  OpenCode keeps its sessions in its own database, and gives one out as
  JSON with `opencode session export <id> --standalone`, which works from
  any folder; it runs in `Joseph.Harness.OpenCode.command_dir/0`. The ID is
  the one the adapter chose (`ses_joseph_` and the Joseph session's ID), so
  nothing an agent wrote is ever passed to the command.

  A session in the sandbox (`Joseph.Sandbox`) has its database in its own
  home, with settings and plugins the task can write beside it, so its
  export runs in the sandbox too (`Joseph.Sandbox.run_in_home/4`), and
  the server only reads what it prints. OpenCode makes a database where it
  finds none, and a log, folders and settings beside it. So the export
  runs only when the task's database is there, and is told to keep all the
  rest in the sandbox's `/run`, which goes when it ends. The database is
  the one in the home and no copy, so what an agent at work has written to
  SQLite's write-ahead log is read too.

  The format is not a documented interface. This is what OpenCode 2.3
  writes: `info`, the session, and `messages`, in order, each with a
  `type` and `time.created` in milliseconds:

    * `user`: a message the agent was given, in `text`
    * `assistant`: one step of the agent's, whose `content` is a list of
      `text` (what it wrote), `reasoning` (left out) and `tool` parts. A
      tool part has a `name` and a `state` with `status` (`completed` or
      `error`), `input`, `content` (the result, a list of text parts)
      and, for an error, `error` with `type` and `message`
    * `idle`: the end of a turn, with `outcome` (`succeeded`, `failed`)
      and, for a failure, `error`
    * `compaction`: with `status` `completed`, the `summary` that replaced
      the conversation so far

  Every other type (a shell command a person ran, the model or agent
  switched, synthetic context) is left out.
  """

  alias Joseph.Harness.OpenCode
  alias Joseph.Transcript

  @timeout 30_000

  @doc """
  The window of the session's transcript that `opts` asks for (see
  `Joseph.Transcript.new/1`), as `Joseph.Harness.ClaudeCode.Transcript.read/2`
  gives it.
  """
  def read(session, opts \\ []) do
    with {:ok, export} <- export(session) do
      {:ok, window(export, opts)}
    end
  end

  @doc "The session's export, decoded: `{:ok, map}` or `{:error, reason}`."
  def export(session) do
    native_id = OpenCode.native_id(session)

    with true <- session.native_session_id == native_id || {:error, :not_started},
         {:ok, dir} <- OpenCode.command_dir() do
      config = Application.get_env(:joseph, OpenCode, [])
      command = Keyword.get(config, :command, "opencode")
      args = ["session", "export", native_id, "--standalone"]
      # A long session's export is large, but not without end.
      opts = [timeout: @timeout, max_output: 64_000_000]

      case run(session, command, args, opts, dir) do
        {output, 0} ->
          case Jason.decode(output) do
            {:ok, %{"messages" => messages} = export} when is_list(messages) -> {:ok, export}
            _ -> {:error, :unreadable}
          end

        {_output, _status} ->
          {:error, :missing}

        :timeout ->
          {:error, :timeout}
      end
    else
      {:error, :not_started} -> {:error, :not_started}
      {:error, _reason} -> {:error, :unsafe_folder}
    end
  rescue
    ErlangError -> {:error, :missing}
  end

  # Run by the shell in the sandbox, where the task's home is and where a
  # link the task made leads nowhere outside it.
  @if_there ~s([ -f "$OPENCODE_DB" ] || exit 1; exec "$@")

  defp run(%{sandbox: true} = session, command, args, opts, _dir) do
    database = Path.join(Joseph.Sandbox.user_home(), ".local/share/opencode/opencode.db")

    env =
      [{"OPENCODE_DB", database}] ++
        for name <- ~w(DATA STATE CACHE CONFIG),
            do: {"XDG_#{name}_HOME", "/run/opencode/" <> String.downcase(name)}

    args = ["-c", @if_there, "sh", command | args]
    Joseph.Sandbox.run_in_home(session, "/bin/sh", args, [env: env] ++ opts)
  end

  defp run(_session, command, args, opts, dir),
    do: Joseph.Command.run(command, args, [cd: dir] ++ opts)

  @doc "The window `opts` asks for, from a decoded export."
  def window(%{"messages" => messages}, opts) do
    state =
      Enum.reduce(messages, %{window: Transcript.new(opts), skipped: 0}, fn
        %{} = message, state -> message(message, state)
        _other, state -> %{state | skipped: state.skipped + 1}
      end)

    state.window |> Transcript.finish() |> Map.put(:skipped, state.skipped)
  end

  defp message(%{"type" => "user"} = message, state) do
    text = text(message["text"])
    if blank?(text), do: state, else: add(state, %{kind: "input", at: at(message), text: text})
  end

  defp message(%{"type" => "assistant", "content" => content} = message, state)
       when is_list(content) do
    Enum.reduce(content, state, &part(&1, at(message), &2))
  end

  defp message(%{"type" => "idle"} = message, state) do
    text =
      case message do
        %{"outcome" => "failed", "error" => %{} = error} ->
          "The turn failed: " <> (text(error["message"]) |> fallback(text(error["type"])))

        %{"outcome" => "failed"} ->
          "The turn failed."

        _ ->
          "The turn ended."
      end

    add(state, %{kind: "turn_ended", at: at(message), text: text})
  end

  defp message(%{"type" => "compaction", "status" => "completed"} = message, state) do
    add(state, %{kind: "compacted", at: at(message), text: text(message["summary"])})
  end

  defp message(_message, state), do: state

  defp part(%{"type" => "text", "text" => text}, at, state) when is_binary(text) do
    if blank?(text), do: state, else: add(state, %{kind: "said", at: at, text: text})
  end

  defp part(%{"type" => "tool", "name" => name} = part, at, state) do
    tool_state = map(part["state"])
    call = Transcript.next(state.window)

    state =
      add(state, %{
        kind: "tool_call",
        at: at,
        tool: name,
        text: input(tool_state["input"]),
        arguments: arguments(tool_state["input"])
      })

    case tool_state["status"] do
      "completed" ->
        add(state, %{
          kind: "tool_result",
          at: at,
          tool: name,
          call: call,
          text: text(tool_state["content"])
        })

      "error" ->
        error =
          case tool_state["error"] do
            message when is_binary(message) -> %{"message" => message}
            error -> map(error)
          end

        add(state, %{
          kind: "tool_result",
          at: at,
          tool: name,
          call: call,
          error: true,
          text: text(error["message"]) |> fallback(text(error["type"]))
        })

      _running ->
        state
    end
  end

  defp part(_part, _at, state), do: state

  # The export is not a documented interface, so a field that should be
  # an object and is not counts as empty.
  defp map(%{} = map), do: map
  defp map(_other), do: %{}

  defp add(state, entry) do
    entry = for {key, value} <- entry, value not in [nil, false], into: %{}, do: {key, value}
    %{state | window: Transcript.add(state.window, Map.put_new(entry, :text, ""))}
  end

  defp at(%{"time" => %{"created" => ms}}) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> DateTime.to_iso8601(at)
      _ -> nil
    end
  end

  defp at(_message), do: nil

  defp blank?(text), do: String.trim(text) == ""

  defp fallback("", other), do: other
  defp fallback(text, _other), do: text

  # What a message or a tool's result holds, as text. Pictures and other
  # parts that are not text are named and left out.
  defp text(text) when is_binary(text), do: text

  defp text(parts) when is_list(parts) do
    Enum.map_join(parts, "\n", fn
      %{"text" => text} when is_binary(text) -> text
      %{"type" => type} when is_binary(type) -> "[#{type}]"
      text when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp text(nil), do: ""
  defp text(other), do: Jason.encode!(other)

  # A tool's input with one argument to a line.
  defp input(%{} = input), do: Transcript.arguments(input)

  defp input(nil), do: ""
  defp input(other), do: Jason.encode!(other)

  # The arguments as an object, which `Joseph.Transcript.present/2` masks
  # as data before it makes their lines.
  defp arguments(%{} = arguments), do: arguments
  defp arguments(_other), do: nil
end
