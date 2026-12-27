defmodule Joseph.Harness.Codex.Transcript do
  @moduledoc """
  Reads the rollout Codex keeps for a session: its transcript.

  Codex writes one JSON object to a line, in
  `<CODEX_HOME>/sessions/<year>/<month>/<day>/rollout-<time>-<thread ID>.jsonl`.
  The file is found by the thread ID alone, which Codex reported in a hook
  and the server keeps as the native session ID, so no path from the agent
  or from a hook is ever followed. `<CODEX_HOME>` is `CODEX_HOME`, or
  `.codex` in the home directory, unless `:home` under
  `config :joseph, Joseph.Harness.Codex` names it. For a session in the
  sandbox it is `.codex` in the task's own home (`sessions_dir/1`).

  The format is not a documented interface. This is what Codex 0.177
  writes, and what is read from it. Every line has a `type` and a
  `payload`:

    * `response_item` with a payload of type `message`: the conversation.
      A `user` message is one the agent was given, unless it is context
      Codex adds itself, which is a block in tags such as
      `<environment_context>`. An `assistant` message is what the agent
      wrote. A `developer` message is instructions and is left out.
    * `response_item` of type `function_call` or `custom_tool_call` (a
      tool call, with `name`, `arguments` or `input`, and `call_id`) and
      `function_call_output` or `custom_tool_call_output` (its result).
    * `compacted`: the summary that replaced the conversation so far.
    * `event_msg` of type `task_complete`: the end of a turn, with an
      `error` when the turn failed.
    * `turn_context`: the model and effort a turn runs with.

  Every other line is bookkeeping and is skipped. A line that should hold
  an entry and cannot be read is counted and skipped.
  """

  alias Joseph.Sessions.Session
  alias Joseph.Transcript

  @markers [
    ~s("type":"response_item"),
    ~s("type":"compacted"),
    ~s("type":"task_complete")
  ]

  # Context Codex puts in a user message of its own.
  @context_tags ~w(environment_context user_instructions permissions_instructions
                   turn_aborted user_shell_command subagent_notification)

  @doc """
  The window of the session's rollout that `opts` asks for (see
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
  Where the session's rollout is: `{:ok, path}`, `{:error, :not_started}`
  for a session that has no thread ID yet, or `{:error, :missing}`.
  """
  def path(%Session{native_session_id: native_id} = session) do
    with true <- is_binary(native_id),
         {:ok, id} <- Ecto.UUID.cast(native_id) do
      find(session, id)
    else
      _ -> {:error, :not_started}
    end
  end

  defp find(session, id) do
    key = {__MODULE__, sessions_dir(session), id}

    case :persistent_term.get(key, nil) do
      path when is_binary(path) ->
        if own?(session, path), do: {:ok, path}, else: search(session, key, id)

      nil ->
        search(session, key, id)
    end
  end

  defp search(session, key, id) do
    [sessions_dir(session), "*", "*", "*", "rollout-*-#{id}.jsonl"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.filter(&own?(session, &1))
    |> Enum.max(fn -> nil end)
    |> case do
      nil ->
        {:error, :missing}

      path ->
        :persistent_term.put(key, path)
        {:ok, path}
    end
  end

  # A link could point anywhere, so only a plain file counts. A sandboxed
  # agent can write to its home, so a folder on the way to the file may be
  # a link it made: the file must really be inside that home.
  defp own?(%Session{sandbox: true, id: id}, path),
    do: regular?(path) and Joseph.Sandbox.inside_home?(id, path)

  defp own?(%Session{}, path), do: regular?(path)

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  @doc """
  The folder Codex keeps `session`'s rollouts under. An agent in the
  sandbox has a home of its own (`Joseph.Sandbox.home/1`), and its
  rollouts are there.
  """
  def sessions_dir(%Session{sandbox: true, id: id}),
    do: Path.join([Joseph.Sandbox.home(id), ".codex", "sessions"])

  def sessions_dir(%Session{}), do: sessions_dir()

  @doc "The folder Codex keeps its rollouts under."
  def sessions_dir, do: Path.join(home(), "sessions")

  @doc "Codex's own folder: `CODEX_HOME`, or `.codex` in the home directory."
  def home do
    config = Application.get_env(:joseph, Joseph.Harness.Codex, [])

    Keyword.get_lazy(config, :home, fn ->
      case System.get_env("CODEX_HOME") do
        dir when dir in [nil, ""] -> Path.join(System.user_home!(), ".codex")
        dir -> dir
      end
    end)
  end

  # How much of the end of a rollout is searched for the state of a turn.
  @tail 512 * 1024

  @doc """
  The model and effort of the last turn in the rollout, as a map with
  `:model` and `:effort` where the rollout names them.
  """
  def last_turn_context(%Session{} = session) do
    with {:ok, path} <- path(session) do
      path
      |> tail_lines()
      |> Enum.reverse()
      |> Enum.find_value(%{}, fn line ->
        with true <- String.contains?(line, ~s("type":"turn_context")),
             {:ok, %{"type" => "turn_context", "payload" => %{} = payload}} <- Jason.decode(line) do
          %{model: payload["model"], effort: payload["effort"]}
        else
          _ -> nil
        end
      end)
    else
      _ -> %{}
    end
  end

  @doc """
  How the turn `turn_id` ended, as far as the rollout shows:
  `{:failed, %{error: kind, message: text}}` when it is the latest turn and
  it ended in an error, `:completed` when it ended otherwise, `:superseded`
  when a later turn has begun, and `:pending` while it has not ended.
  """
  def turn_outcome(%Session{} = session, turn_id) when is_binary(turn_id) do
    with {:ok, path} <- path(session) do
      path
      |> tail_lines()
      |> Enum.reduce(:pending, &outcome(&1, turn_id, &2))
    else
      _ -> :pending
    end
  end

  defp outcome(line, turn_id, acc) do
    with true <- String.contains?(line, ["task_started", "task_complete"]),
         {:ok, %{"type" => "event_msg", "payload" => %{"type" => type} = payload}} <-
           Jason.decode(line) do
      case {type, payload["turn_id"]} do
        {"task_started", ^turn_id} -> :pending
        {"task_started", _other} -> if acc == :pending, do: acc, else: :superseded
        {"task_complete", ^turn_id} -> completion(payload)
        _ -> acc
      end
    else
      _ -> acc
    end
  end

  defp completion(%{"error" => %{} = error}) do
    {:failed, %{error: error["codex_error_info"], message: error["message"]}}
  end

  defp completion(%{"error" => message}) when is_binary(message),
    do: {:failed, %{error: nil, message: message}}

  defp completion(_payload), do: :completed

  defp tail_lines(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, max(size - @tail, 0), @tail) do
          {:ok, tail} when is_binary(tail) -> String.split(tail, "\n", trim: true)
          _ -> []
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
        {:ok, %{} = entry} -> entry(entry, state)
        _ -> %{state | skipped: state.skipped + 1}
      end
    else
      state
    end
  end

  defp entry(%{"type" => "response_item", "payload" => %{} = item} = entry, state) do
    item(item, entry["timestamp"], state)
  end

  defp entry(%{"type" => "compacted", "payload" => %{} = payload} = entry, state) do
    add(state, %{kind: "compacted", at: entry["timestamp"], text: text(payload["message"])})
  end

  defp entry(
         %{"type" => "event_msg", "payload" => %{"type" => "task_complete"} = payload} = entry,
         state
       ) do
    seconds =
      case payload["duration_ms"] do
        ms when is_number(ms) -> " after #{round(ms / 1000)} seconds"
        _ -> ""
      end

    text =
      case completion(payload) do
        {:failed, %{message: message}} -> "The turn failed#{seconds}: #{message}"
        _ -> "The turn ended#{seconds}."
      end

    add(state, %{kind: "turn_ended", at: entry["timestamp"], text: text})
  end

  defp entry(_entry, state), do: state

  defp item(%{"type" => "message", "role" => "user", "content" => content}, at, state) do
    text = text(content)

    if context?(text) or String.trim(text) == "",
      do: state,
      else: add(state, %{kind: "input", at: at, text: text})
  end

  defp item(%{"type" => "message", "role" => "assistant", "content" => content}, at, state) do
    text = text(content)
    if String.trim(text) == "", do: state, else: add(state, %{kind: "said", at: at, text: text})
  end

  defp item(%{"type" => type, "name" => name} = item, at, state)
       when type in ["function_call", "custom_tool_call", "local_shell_call"] do
    calls =
      if is_binary(item["call_id"]),
        do: Map.put(state.calls, item["call_id"], {name, Transcript.next(state.window)}),
        else: state.calls

    input = item["arguments"] || item["input"] || item["action"]

    add(%{state | calls: calls}, %{
      kind: "tool_call",
      at: at,
      tool: name,
      text: input(input),
      arguments: arguments(input)
    })
  end

  defp item(%{"type" => type} = item, at, state)
       when type in ["function_call_output", "custom_tool_call_output"] do
    {tool, call} = Map.get(state.calls, item["call_id"], {nil, nil})
    output = item["output"]

    error =
      case output do
        %{"success" => false} -> true
        _ -> false
      end

    add(state, %{
      kind: "tool_result",
      at: at,
      tool: tool,
      call: call,
      error: error,
      text: text(output)
    })
  end

  defp item(_item, _at, state), do: state

  # A user message that is only blocks of Codex's own context.
  defp context?(text) do
    text = String.trim(text)

    Enum.any?(@context_tags, &String.starts_with?(text, "<#{&1}>")) or
      String.starts_with?(text, "# AGENTS.md instructions")
  end

  defp add(state, entry) do
    entry = for {key, value} <- entry, value not in [nil, false], into: %{}, do: {key, value}
    %{state | window: Transcript.add(state.window, Map.put_new(entry, :text, ""))}
  end

  # What a message or a tool's output holds, as text. Pictures and other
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
  defp text(%{"output" => output}), do: text(output)
  defp text(nil), do: ""
  defp text(other), do: Jason.encode!(other)

  # A tool's arguments with one to a line. Codex gives a function call's
  # arguments as a JSON string.
  defp input(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = arguments} -> input(arguments)
      _ -> text
    end
  end

  defp input(%{} = input), do: Transcript.arguments(input)

  defp input(nil), do: ""
  defp input(other), do: Jason.encode!(other)

  # The arguments as an object, which `Joseph.Transcript.present/2` masks
  # as data before it makes their lines.
  defp arguments(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = arguments} -> arguments
      _ -> nil
    end
  end

  defp arguments(%{} = arguments), do: arguments
  defp arguments(_other), do: nil
end
