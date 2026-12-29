defmodule Joseph.Harness.ClaudeCode.Transcript do
  @moduledoc """
  Reads the transcript Claude Code keeps for a session.

  Claude Code writes one JSON object to a line, in
  `<config>/projects/<working directory, with every other character made
  a dash>/<session ID>.jsonl`. The file is found by the session ID alone,
  which the server chose at launch, so no path from the agent or from a
  hook is ever followed. `<config>` is `CLAUDE_CONFIG_DIR`, or `.claude`
  in the home directory, unless `:projects_dir` under
  `config :joseph, Joseph.Harness.ClaudeCode` names the folder.

  The format is not a documented interface. This is what Claude Code
  2.1 writes, and what is read from it:

    * `type: "user"` with `message.content` as a string, or as blocks of
      type `text`: a message the agent was given. One marked `isMeta` is
      a reminder from Claude Code itself and is left out. One marked
      `isCompactSummary` is the summary that replaced the conversation
      so far.
    * `type: "user"` with blocks of type `tool_result`: the result of
      the tool call named by `tool_use_id`, with `is_error`.
    * `type: "assistant"` with blocks of type `text` (what the agent
      wrote) and `tool_use` (`name`, `input`, `id`). Blocks of type
      `thinking` hold no text and are left out.
    * `type: "attachment"` whose attachment is a `queued_command`: a
      message typed in while the agent worked. Those that come from the
      agent's own subagents and background commands are left out.
    * `type: "system"` with `subtype: "turn_duration"`: the end of a
      turn.

  Every other line is bookkeeping (requests, snapshots, titles) and is
  skipped without being decoded, as is anything marked `isSidechain`,
  which belongs to a subagent. A line that should hold an entry and
  cannot be read is counted and skipped; the last line of a transcript
  that is being written is often one.

  An agent in the sandbox writes its transcript in a home of its own,
  where it can put anything in the file's place between one look and
  the next. So the transcript of such a session is opened once, through
  `Joseph.VerifiedFile`, below that home, and everything is read from
  the open file: `read/2` its lines and `tail/2` its end. A link, a
  FIFO, a device, or a file with another name is refused and never
  followed or waited on. The read is bounded too: a transcript of more
  than 256 MiB is `{:error, :too_large}`, and a line longer than 64 MiB
  is skipped and counted. The transcript of an agent that is not in the
  sandbox is in the user's own folder and is read by its path.
  """

  alias Joseph.Sessions.Session
  alias Joseph.Transcript
  alias Joseph.VerifiedFile

  # The most of a sandboxed agent's transcript that is read, and the
  # longest line of it that is kept in memory.
  @scan_limit 256 * 1024 * 1024
  @line_limit 64 * 1024 * 1024
  @chunk 64 * 1024
  @before_open {__MODULE__, :before_open}

  # A line is decoded only if it could be one of these.
  @markers [
    ~s("type":"user"),
    ~s("type":"assistant"),
    ~s("type":"attachment"),
    ~s("type":"system")
  ]

  @doc """
  The window of the session's transcript that `opts` asks for (see
  `Joseph.Transcript.new/1`): `{:ok, map}` with `:entries`, `:total`,
  `:earlier` and `:skipped`, the number of lines that could not be read.
  `{:error, :not_started}` for a session that was never launched,
  `{:error, :missing}` when there is no transcript for it, and for an
  agent in the sandbox `{:error, :too_large}` when the transcript is over
  the limit (see the moduledoc).
  """
  def read(session, opts \\ [])

  def read(%Session{sandbox: true} = session, opts) do
    with {:ok, file} <- open(session) do
      try do
        state = %{window: Transcript.new(opts), calls: %{}, skipped: 0}

        with {:ok, state} <- lines(file, state) do
          {:ok, state.window |> Transcript.finish() |> Map.put(:skipped, state.skipped)}
        end
      after
        VerifiedFile.close(file)
      end
    end
  end

  def read(%Session{} = session, opts) do
    with {:ok, path} <- path(session) do
      state =
        path
        |> File.stream!()
        |> Enum.reduce(%{window: Transcript.new(opts), calls: %{}, skipped: 0}, &line/2)

      {:ok, state.window |> Transcript.finish() |> Map.put(:skipped, state.skipped)}
    end
  rescue
    # The file can go between being found and being read.
    File.Error -> {:error, :missing}
  end

  @doc """
  The last `bytes` bytes of the transcript of a session in the sandbox,
  or the whole of a shorter one: `{:ok, text}`, or an error as for
  `read/2`. It is read from the file opened as `read/2` opens it.
  """
  def tail(%Session{sandbox: true} = session, bytes) when is_integer(bytes) and bytes > 0 do
    with {:ok, file} <- open(session) do
      try do
        case VerifiedFile.pread(file, max(file.size - bytes, 0), bytes) do
          {:ok, text} when is_binary(text) -> {:ok, text}
          :eof -> {:ok, ""}
          _ -> {:error, :missing}
        end
      after
        VerifiedFile.close(file)
      end
    end
  end

  # The transcript of a session in the sandbox, open: the newest that
  # `path/1` finds, at its place below the session's home and nowhere
  # else. What `path/1` saw only says which file to ask for.
  defp open(%Session{id: id} = session) do
    with {:ok, path} <- path(session) do
      segments = [".claude", "projects", Path.basename(Path.dirname(path)), Path.basename(path)]

      case VerifiedFile.open(Joseph.Sandbox.home(id), segments, before_open: before_open()) do
        {:ok, file} -> {:ok, file}
        :error -> {:error, :missing}
      end
    end
  end

  # A test puts something in the transcript's place just before it is
  # opened, with a function under `@before_open` in the reading process's
  # dictionary (`Joseph.VerifiedFile`'s `:before_open`).
  defp before_open, do: Process.get(@before_open)

  # Every line of the open file, through `line/2`. No more of a line
  # than `@line_limit` is ever held.
  defp lines(%{size: size}, _state) when size > @scan_limit, do: {:error, :too_large}
  defp lines(file, state), do: lines(file, state, [], 0, 0)

  defp lines(_file, _state, _held, _length, read) when read > @scan_limit,
    do: {:error, :too_large}

  defp lines(%{fd: fd} = file, state, held, length, read) do
    case :file.read(fd, @chunk) do
      {:ok, bytes} ->
        {state, held, length} = split(bytes, state, held, length)
        lines(file, state, held, length, read + byte_size(bytes))

      :eof ->
        {:ok, finish(state, held)}

      {:error, _reason} ->
        {:error, :missing}
    end
  end

  # `held` is the start of a line whose end has not been read, newest
  # part first, and `length` its bytes; `:skip` is a line that is too
  # long, of which nothing is held.
  defp split(bytes, state, held, length) do
    case :binary.split(bytes, "\n") do
      [rest] ->
        hold(rest, state, held, length)

      [ending, rest] ->
        split(rest, finish(state, hold_part(ending, held, length)), [], 0)
    end
  end

  defp hold(rest, state, held, length) do
    case hold_part(rest, held, length) do
      :skip -> {state, :skip, 0}
      held -> {state, held, length + byte_size(rest)}
    end
  end

  defp hold_part(_part, :skip, _length), do: :skip
  defp hold_part(part, _held, length) when length + byte_size(part) > @line_limit, do: :skip
  defp hold_part(part, held, _length), do: [part | held]

  defp finish(state, []), do: state
  defp finish(state, :skip), do: %{state | skipped: state.skipped + 1}
  defp finish(state, held), do: line(held |> Enum.reverse() |> IO.iodata_to_binary(), state)

  @doc """
  Where the session's transcript is: `{:ok, path}`, or an error as for
  `read/2`.
  """
  def path(%Session{native_session_id: native_id} = session) do
    # The ID goes into a file name, so it has to be the kind the server
    # makes and nothing else.
    with true <- is_binary(native_id),
         {:ok, id} <- Ecto.UUID.cast(native_id) do
      projects = projects_dir(session)

      projects
      |> File.ls()
      |> case do
        {:ok, dirs} -> dirs
        _ -> []
      end
      |> Enum.map(&Path.join([projects, &1, id <> ".jsonl"]))
      |> Enum.flat_map(fn path ->
        # A link could point anywhere, so only a plain file counts, and
        # for an agent in the sandbox only one that is in its own home.
        with {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(path, time: :posix),
             true <- own?(session, path) do
          [{mtime, path}]
        else
          _ -> []
        end
      end)
      |> Enum.max(fn -> nil end)
      |> case do
        {_mtime, path} -> {:ok, path}
        nil -> {:error, :missing}
      end
    else
      _ -> {:error, :not_started}
    end
  end

  # A sandboxed agent can write to its home, so a folder on the way to
  # the file may be a link it made.
  defp own?(%Session{sandbox: true, id: id}, path) do
    home = Joseph.Workspaces.Git.Dirs.real(Joseph.Sandbox.home(id))
    String.starts_with?(Joseph.Workspaces.Git.Dirs.real(path), home <> "/")
  end

  defp own?(%Session{}, _path), do: true

  @doc """
  The folder Claude Code keeps `session`'s transcript under. An agent in
  the sandbox has a home of its own (`Joseph.Sandbox.home/1`), and its
  transcript is there.
  """
  def projects_dir(%Session{sandbox: true, id: id}),
    do: Path.join([Joseph.Sandbox.home(id), ".claude", "projects"])

  def projects_dir(%Session{}), do: projects_dir()

  @doc "The folder Claude Code keeps its transcripts under."
  def projects_dir do
    config = Application.get_env(:joseph, Joseph.Harness.ClaudeCode, [])

    Keyword.get_lazy(config, :projects_dir, fn ->
      case System.get_env("CLAUDE_CONFIG_DIR") do
        dir when dir in [nil, ""] -> Path.join([System.user_home!(), ".claude", "projects"])
        dir -> Path.join(dir, "projects")
      end
    end)
  end

  defp line(line, state) do
    if String.contains?(line, @markers) do
      # The strings are copied, so that a kept entry does not hold the
      # whole of a long line in memory.
      case Jason.decode(line, strings: :copy) do
        {:ok, %{} = entry} -> entry(entry, state)
        _ -> %{state | skipped: state.skipped + 1}
      end
    else
      state
    end
  end

  defp entry(%{"isSidechain" => true}, state), do: state

  defp entry(%{"type" => "user", "isMeta" => true}, state), do: state

  defp entry(%{"type" => "user", "isCompactSummary" => true} = entry, state) do
    add(state, %{kind: "compacted", at: entry["timestamp"], text: text(content(entry))})
  end

  defp entry(%{"type" => "user"} = entry, state) do
    case content(entry) do
      text when is_binary(text) ->
        add(state, %{kind: "input", at: entry["timestamp"], text: text})

      blocks when is_list(blocks) ->
        Enum.reduce(blocks, state, &user_block(&1, entry["timestamp"], &2))

      _ ->
        state
    end
  end

  defp entry(%{"type" => "assistant"} = entry, state) do
    case content(entry) do
      blocks when is_list(blocks) ->
        Enum.reduce(blocks, state, &assistant_block(&1, entry["timestamp"], &2))

      text when is_binary(text) ->
        add(state, %{kind: "said", at: entry["timestamp"], text: text})

      _ ->
        state
    end
  end

  defp entry(
         %{"type" => "attachment", "attachment" => %{"type" => "queued_command"} = command} =
           entry,
         state
       ) do
    kind = is_map(command["origin"]) && command["origin"]["kind"]
    prompt = text(command["prompt"])

    if command["commandMode"] == "prompt" and kind not in ["peer", "task-notification"] and
         prompt != "" do
      add(state, %{kind: "input", at: command["timestamp"] || entry["timestamp"], text: prompt})
    else
      state
    end
  end

  defp entry(%{"type" => "system", "subtype" => "turn_duration"} = entry, state) do
    text =
      case entry["durationMs"] do
        ms when is_number(ms) -> "The turn ended after #{round(ms / 1000)} seconds."
        _ -> "The turn ended."
      end

    add(state, %{kind: "turn_ended", at: entry["timestamp"], text: text})
  end

  defp entry(_entry, state), do: state

  defp content(%{"message" => %{"content" => content}}), do: content
  defp content(_entry), do: nil

  defp user_block(%{"type" => "tool_result"} = block, at, state) do
    {tool, call} = Map.get(state.calls, block["tool_use_id"], {nil, nil})

    add(state, %{
      kind: "tool_result",
      at: at,
      tool: tool,
      call: call,
      error: block["is_error"] == true,
      text: text(block["content"])
    })
  end

  defp user_block(%{"type" => "text", "text" => text}, at, state) when is_binary(text),
    do: add(state, %{kind: "input", at: at, text: text})

  defp user_block(%{"type" => type}, at, state) when is_binary(type),
    do: add(state, %{kind: "input", at: at, text: "[#{type}]"})

  defp user_block(_block, _at, state), do: state

  defp assistant_block(%{"type" => "text", "text" => text}, at, state) when is_binary(text) do
    if String.trim(text) == "", do: state, else: add(state, %{kind: "said", at: at, text: text})
  end

  defp assistant_block(%{"type" => "tool_use", "name" => name} = block, at, state) do
    calls =
      if is_binary(block["id"]),
        do: Map.put(state.calls, block["id"], {name, Transcript.next(state.window)}),
        else: state.calls

    add(%{state | calls: calls}, %{
      kind: "tool_call",
      at: at,
      tool: name,
      text: input(block["input"]),
      arguments: arguments(block["input"])
    })
  end

  defp assistant_block(_block, _at, state), do: state

  defp add(state, entry) do
    entry = for {key, value} <- entry, value not in [nil, false], into: %{}, do: {key, value}
    %{state | window: Transcript.add(state.window, Map.put_new(entry, :text, ""))}
  end

  # What a message or a tool result holds, as text. Pictures and other
  # things that are not text are named and left out.
  defp text(text) when is_binary(text), do: text

  defp text(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"type" => "tool_reference", "tool_name" => name} -> "[tool #{name}]"
      %{"type" => type} when is_binary(type) -> "[#{type}]"
      text when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp text(_other), do: ""

  # A tool's input with one argument to a line, so that a command reads
  # as it was written and not as a JSON string.
  defp input(%{} = input), do: Transcript.arguments(input)

  defp input(nil), do: ""
  defp input(other), do: Jason.encode!(other)

  # The arguments as an object, which `Joseph.Transcript.present/2` masks
  # as data before it makes their lines.
  defp arguments(%{} = arguments), do: arguments
  defp arguments(_other), do: nil
end
