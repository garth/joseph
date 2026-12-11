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
  """

  alias Joseph.Sessions.Session
  alias Joseph.Transcript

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
  `{:error, :not_started}` for a session that was never launched and
  `{:error, :missing}` when there is no transcript for it.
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
    # The file can go between being found and being read.
    File.Error -> {:error, :missing}
  end

  @doc """
  Where the session's transcript is: `{:ok, path}`, or an error as for
  `read/2`.
  """
  def path(%Session{native_session_id: native_id}) do
    # The ID goes into a file name, so it has to be the kind the server
    # makes and nothing else.
    with true <- is_binary(native_id),
         {:ok, id} <- Ecto.UUID.cast(native_id) do
      projects = projects_dir()

      projects
      |> File.ls()
      |> case do
        {:ok, dirs} -> dirs
        _ -> []
      end
      |> Enum.map(&Path.join([projects, &1, id <> ".jsonl"]))
      |> Enum.flat_map(fn path ->
        # A link could point anywhere, so only a plain file counts.
        case File.lstat(path, time: :posix) do
          {:ok, %File.Stat{type: :regular, mtime: mtime}} -> [{mtime, path}]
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

  # How much of the end of a transcript is searched for a refused compaction.
  @compact_tail 256 * 1024

  @doc """
  What Claude Code said when it turned down a `/compact` run at or after
  `since`, or `nil`. A refusal is written as `type: "system"` with
  `subtype: "local_command"`, `commandRun.command` of `compact` and the
  text in `<local-command-stdout>` or `<local-command-stderr>`. A
  compaction that worked writes its output as a `user` entry instead,
  after a `compact_boundary`, so it is not taken for a refusal.
  """
  def compact_failure(%Session{} = session, %DateTime{} = since) do
    with {:ok, path} <- path(session),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, tail} <- read_tail(path, size) do
      tail
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.contains?(&1, ~s("local_command")))
      |> Enum.flat_map(fn line ->
        case Jason.decode(line) do
          {:ok, entry} -> [entry]
          _ -> []
        end
      end)
      |> Enum.filter(&refused_compact?(&1, since))
      |> List.last()
      |> case do
        nil -> nil
        entry -> command_output(entry["content"])
      end
    else
      _ -> nil
    end
  end

  defp read_tail(path, size) do
    File.open(path, [:read, :binary], fn file ->
      case :file.pread(file, max(size - @compact_tail, 0), @compact_tail) do
        {:ok, data} when is_binary(data) -> data
        _ -> ""
      end
    end)
  end

  defp refused_compact?(
         %{
           "type" => "system",
           "subtype" => "local_command",
           "commandRun" => %{"command" => "compact"},
           "timestamp" => timestamp
         },
         since
       )
       when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, at, _offset} -> DateTime.compare(at, since) != :lt
      _ -> false
    end
  end

  defp refused_compact?(_entry, _since), do: false

  defp command_output(content) when is_binary(content) do
    text =
      content
      |> String.replace(~r/<\/?local-command-(stdout|stderr)>/, "")
      |> String.replace(~r/\e\[[0-9;]*m/, "")
      |> String.trim()

    if text == "", do: "Claude Code did not compact the conversation.", else: text
  end

  defp command_output(_content), do: "Claude Code did not compact the conversation."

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
      text: input(block["input"])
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
  defp input(%{} = input) do
    input
    |> Enum.sort()
    |> Enum.map_join("\n", fn
      {key, value} when is_binary(value) -> "#{key}: #{value}"
      {key, value} -> "#{key}: #{Jason.encode!(value)}"
    end)
  end

  defp input(nil), do: ""
  defp input(other), do: Jason.encode!(other)
end
