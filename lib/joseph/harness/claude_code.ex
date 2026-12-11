defmodule Joseph.Harness.ClaudeCode do
  @moduledoc """
  Runs Claude Code in tmux.

  Each session gets two files in its runtime directory: an MCP
  configuration that points Claude Code at `joseph mcp`, and a settings
  file whose hooks call `joseph signal` at turn boundaries. The server
  chooses the Claude Code session ID at launch and stores it as the native
  session ID, which is what `--resume` takes later.

  Claude Code asks whether it may trust a directory it has not seen before,
  and waits at that prompt without running any hook. It treats a directory
  as trusted when one of its parents is, so before each launch the adapter
  marks the directory that holds the task working directories as trusted
  (see `Joseph.Harness.ClaudeCode.Trust`).

  Agents run in Claude Code's `auto` permission mode, in which a classifier
  decides each action and the agent is not asked. Whatever does reach a
  permission prompt goes to the server through a `PermissionRequest` hook
  that runs `joseph permission`, which waits for
  `Joseph.Sessions.answer_permission/4`. When there is no decision the
  prompt stays in the terminal.

  A message for an agent in the middle of a turn is typed into its prompt
  straight away (`interject/2`), and Claude Code gives it to the agent at
  its next step. It is held back while the screen shows anything but the
  empty prompt (see `Joseph.Harness.ClaudeCode.Screen`).

  Joseph's own agent (the role `:coordinator`) is launched with
  `--tools ""` and `--strict-mcp-config`, which leave it the server's MCP
  tools and nothing else.

  Every other agent is launched without the tools that put up a dialog
  for a person to answer: `AskUserQuestion`, and `EnterPlanMode` and
  `ExitPlanMode`, whose plan waits for approval. Nobody sits at an
  agent's terminal, so such a dialog would wait for ever. They are named
  in `--disallowedTools`, which takes a bare tool name out of the agent's
  context, and a `PreToolUse` hook refuses a call to one all the same,
  with a reason that sends the agent to `request_input`. Joseph
  needs neither, having none of Claude Code's own tools.

  A turn that ends in an API error runs the `StopFailure` hook and not
  `Stop`, and the adapter signals `turn_failed` with the error. A turn a
  person interrupts runs no hook at all, so the server only learns of
  that from its check on a stalled turn.

  Joseph's conversation can be compacted on request (`compact/2`), by
  typing `/compact` with instructions at the empty prompt. Claude Code
  runs it with no `UserPromptSubmit` or `Stop`. Its `PreCompact` hook
  sends `compacting` and its `PostCompact` hook `compacted`, also when it
  compacts on its own. A compaction it turns down runs no hook after
  `PreCompact`, and `compact_failure/2` finds what it said in the
  transcript. Checked against Claude Code 2.1.331.

  A `Notification` whose type says Claude Code is waiting for a person (a
  permission prompt the `PermissionRequest` hook did not settle, or a
  form an MCP server put up) is what `waiting_at/2` picks out, and
  `screen_tail/1` gives the end of the screen to go with it.

  A session's `model` and `effort` are passed as `--model` and `--effort`,
  at launch and again at each resume. Without them Claude Code uses its
  own settings. Claude Code ignores an effort level it does not know and
  only fails on an unknown model once it is running, so both are checked
  against `options/0` before a session is created.

  The conversation can be read back (`transcript/2`) from the transcript
  Claude Code keeps, which is found by the session ID (see
  `Joseph.Harness.ClaudeCode.Transcript`), and the terminal as it stands
  from tmux (`screen/1`).

  What is in use is read from the last reply in the transcript, where
  Claude Code writes the model and the effort the reply was made with.
  The server asks while a turn runs as well as at each hook, because a
  worker that does its task in one turn completes before any hook that
  ends a turn has run. The `Stop` hook also gives the effort, and that
  wins when it is there. None of this is documented as stable, so a
  value that cannot be read is left unknown.

  Configuration, under `config :joseph, Joseph.Harness.ClaudeCode`:

    * `:models` are the model names a session may ask for (default
      `fable`, `opus`, `sonnet` and `haiku`). A full model name beginning
      `claude-` is always allowed.
    * `:efforts` are the effort levels a session may ask for (default
      `low`, `medium`, `high`, `xhigh` and `max`).

    * `:command` is the Claude Code command (default `claude`).
    * `:permission_mode` is the permission mode (default `auto`). `nil`
      leaves it to Claude Code's own settings.
    * `:args` are extra arguments added to every launch.
    * `:trust`, set to `false`, leaves Claude Code's trust prompt alone.
    * `:config_file` is Claude Code's state file, when it is not in the
      usual place.
    * `:projects_dir` is the folder Claude Code keeps its transcripts
      under, when it is not `projects` in `CLAUDE_CONFIG_DIR` or in
      `.claude` in the home directory.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  alias Joseph.Harness.ClaudeCode.{Screen, Transcript, Trust}
  alias Joseph.Harness.Tmux
  alias Joseph.Paths

  # Claude Code hook events and the signal each one sends.
  @hooks %{
    "SessionStart" => "ready",
    "UserPromptSubmit" => "turn_started",
    "Stop" => "turn_ended",
    "StopFailure" => "turn_failed",
    "Notification" => "notification",
    "PreCompact" => "compacting",
    "PostCompact" => "compacted"
  }

  # Tools that put a dialog on the screen and wait for a person.
  @dialog_tools ~w(AskUserQuestion EnterPlanMode ExitPlanMode)

  @dialog_refusal "Nobody is at this terminal to answer a dialog, so this tool is switched " <>
                    "off in Joseph. To ask a question or get a decision, call the joseph " <>
                    "request_input tool with the whole question and the choices. To show a " <>
                    "plan, put it in request_input or report_progress."

  # The notification types that mean Claude Code waits for a person.
  @waiting ~w(permission_prompt elicitation_dialog elicitation_url_dialog agent_needs_input)

  # How many lines from the end of the screen go into a report.
  @screen_lines 40

  @impl true
  def start(session, brief, context) do
    native_id = Ecto.UUID.generate()

    with :ok <- launch(session, ["--session-id", native_id], brief, context) do
      {:ok, native_id}
    end
  end

  @impl true
  def resume(%{native_session_id: native_id} = session, input, context)
      when is_binary(native_id) do
    launch(session, ["--resume", native_id], input, context)
  end

  def resume(_session, _input, _context), do: {:error, :no_native_session_id}

  @impl true
  def send(session, input) do
    Tmux.submit(session, input, Paths.session_dir(:runtime, session.id))
  end

  # Claude Code takes a message typed while it works and reads it at its
  # next step. The message is typed only when the prompt is on the screen
  # and empty; in a dialog the Enter that sends it would answer the dialog.
  @impl true
  def interject(session, input) do
    case Tmux.capture(session) do
      {:ok, screen} ->
        case Screen.state(screen) do
          :prompt -> send(session, input)
          other -> {:hold, other}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `/compact` is typed like a message, at the empty prompt only, and
  # takes the instructions on the same line. Claude Code runs it there and
  # then, with no `UserPromptSubmit` or `Stop`; the `PreCompact` hook says
  # it has begun and the `PostCompact` hook that it is done.
  @impl true
  def compact(session, instructions) do
    command =
      case instructions && String.trim(instructions) do
        text when is_binary(text) and text != "" ->
          "/compact " <> String.replace(text, ~r/\s+/, " ")

        _ ->
          "/compact"
      end

    case Tmux.capture(session) do
      {:ok, screen} ->
        case Screen.state(screen) do
          :prompt -> send(session, command)
          other -> {:error, {:not_at_prompt, other}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A compaction Claude Code turns down ("Not enough messages to compact.",
  # or an error from the model) runs no hook after `PreCompact`. What it
  # said is in the transcript, as the output of the local command.
  @impl true
  def compact_failure(session, since), do: Transcript.compact_failure(session, since)

  @impl true
  def interrupt(session), do: Tmux.send_key(session, "Escape")

  @impl true
  def stop(session), do: Tmux.kill(session)

  @impl true
  def status(session), do: if(Tmux.alive?(session), do: :running, else: :exited)

  @impl true
  def capabilities,
    do: %{mcp: true, resume: true, structured_output: false, mid_turn_input: true}

  @impl true
  def transcript(session, opts), do: Transcript.read(session, opts)

  # The screen is what a person attached to the terminal would see, which
  # is where a permission prompt or a question shows and the transcript
  # has nothing.
  @impl true
  def screen(session) do
    case Tmux.capture(session) do
      {:ok, screen} ->
        text =
          screen
          |> String.split("\n")
          |> Enum.map(&String.trim_trailing/1)
          |> Enum.join("\n")
          |> String.trim("\n")

        {:ok, %{text: text, state: Atom.to_string(Screen.state(screen))}}

      {:error, _reason} ->
        {:error, :gone}
    end
  end

  @models ~w(fable opus sonnet haiku)
  @efforts ~w(low medium high xhigh max)

  @impl true
  def options do
    config = Application.get_env(:joseph, __MODULE__, [])

    %{
      models: Keyword.get(config, :models, @models),
      model_pattern: ~r/\Aclaude-[a-z0-9][a-z0-9.-]*(\[1m\])?\z/,
      model_hint: "or a full model name beginning claude-",
      efforts: Keyword.get(config, :efforts, @efforts)
    }
  end

  @impl true
  def in_use(session, data) do
    reply = last_reply(transcript_path(session, data))
    hook_effort = is_map(data["effort"]) && data["effort"]["level"]

    for {key, value} <- [
          model: reply[:model],
          effort: if(text?(hook_effort), do: hook_effort, else: reply[:effort])
        ],
        text?(value),
        into: %{},
        do: {key, value}
  end

  defp text?(value), do: is_binary(value) and value != ""

  # The transcript is looked for by the session's ID. The path a hook
  # gives is used only when that finds nothing.
  defp transcript_path(session, data) do
    case Transcript.path(session) do
      {:ok, path} -> path
      _ -> data["transcript_path"]
    end
  end

  # The `Stop` hook gives the text of the agent's final reply as
  # `last_assistant_message`, and Claude Code's hooks reference says to
  # use that and not the transcript, which can lag behind.
  @impl true
  def last_message(_session, data), do: data["last_assistant_message"]

  # Claude Code redraws its spinner for as long as a turn runs, so the
  # time tmux last saw the pane change says whether it is still going.
  @impl true
  def last_output(session), do: Tmux.last_output(session)

  # The `StopFailure` hook gives the kind of error as `error`, sometimes
  # more as `error_details`, and the text Claude Code showed for it as
  # `last_assistant_message`.
  @impl true
  def turn_failure(_session, data) do
    message =
      [data["last_assistant_message"], data["error_details"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.join("\n")

    %{error: data["error"], message: message}
  end

  @impl true
  def waiting_at(_session, %{"notification_type" => type} = data) when type in @waiting do
    message =
      [data["title"], data["message"]] |> Enum.filter(&is_binary/1) |> Enum.join(": ")

    %{kind: type, message: message}
  end

  def waiting_at(_session, _data), do: nil

  @impl true
  def screen_tail(session) do
    case Tmux.capture(session) do
      {:ok, screen} ->
        screen
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.take(-@screen_lines)
        |> Enum.join("\n")

      _ ->
        nil
    end
  end

  # How much of the end of a transcript is searched for the last reply.
  @tail 256 * 1024

  # The model and effort of the last reply in a Claude Code transcript.
  defp last_reply(path) when is_binary(path) do
    with ".jsonl" <- Path.extname(path),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, max(size - @tail, 0), @tail) do
          {:ok, tail} when is_binary(tail) -> last_reply_in(tail)
          _ -> %{}
        end
      after
        File.close(file)
      end
    else
      _ -> %{}
    end
  end

  defp last_reply(_path), do: %{}

  defp last_reply_in(tail) do
    tail
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(%{}, fn line ->
      with true <- String.contains?(line, ~s("assistant")),
           {:ok, %{"type" => "assistant", "message" => %{"model" => model}} = entry} <-
             Jason.decode(line),
           true <- is_binary(model) and entry["isSidechain"] != true,
           # A reply Claude Code made up itself names no real model.
           false <- String.starts_with?(model, "<") do
        # Claude Code itself reads the effort of a reply this way: the one
        # set for that turn alone when there is one, and the session's
        # otherwise.
        %{model: model, effort: entry["perTurnEffort"] || entry["effort"]}
      else
        _ -> nil
      end
    end)
  end

  defp launch(session, session_args, prompt, context) do
    config = Application.get_env(:joseph, __MODULE__, [])
    mcp_file = write_json(context, "mcp.json", mcp_config(context))
    settings_file = write_json(context, "settings.json", settings(context))

    argv =
      [Keyword.get(config, :command, "claude")] ++
        session_args ++
        [
          "--mcp-config",
          mcp_file,
          "--settings",
          settings_file,
          "--append-system-prompt",
          context.instructions,
          # Reporting to Joseph never waits for a permission prompt.
          "--allowedTools",
          "mcp__joseph"
        ] ++
        role_args(context[:role]) ++
        flag("--model", Map.get(session, :model)) ++
        flag("--effort", Map.get(session, :effort)) ++
        permission_mode(Keyword.get(config, :permission_mode, "auto")) ++
        Keyword.get(config, :args, []) ++
        if(prompt, do: ["--", prompt], else: [])

    with :ok <- trust(config, context) do
      Tmux.start(session, launcher(context, argv), context.cwd, launch_env(context))
    end
  end

  # While Joseph's own memory is on, Claude Code's auto memory is off for
  # Joseph's agent, so that it has one memory and that one is the
  # server's. The variable wins over any settings file. Workers keep
  # Claude Code's memory as it is.
  defp launch_env(%{role: :coordinator, memory: true} = context),
    do: Map.put(context.env, "CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")

  defp launch_env(context), do: context.env

  # tmux refuses a command longer than about 16 kB ("command too long"),
  # and the instructions with a long AGENTS.md or a long brief are more
  # than that. So the command goes in a file, and tmux is given only the
  # file's name.
  defp launcher(context, argv) do
    path = Path.join(context.runtime_dir, "launch.sh")
    File.write!(path, "exec " <> Enum.map_join(argv, " ", &shell_quote/1) <> "\n")
    File.chmod!(path, 0o600)
    [System.find_executable("sh") || "/bin/sh", path]
  end

  defp trust(config, context) do
    if Keyword.get(config, :trust, true) do
      Trust.ensure(context.trust_dir, Keyword.get(config, :config_file, Trust.config_file()))
    else
      :ok
    end
  end

  # Joseph gets none of Claude Code's own tools, and no MCP
  # server but Joseph's, whatever the user has set up for themselves.
  defp role_args(:coordinator), do: ["--tools", "", "--strict-mcp-config"]
  # Any other agent has Claude Code's tools, less the ones that would
  # leave it waiting at a dialog.
  defp role_args(_role), do: ["--disallowedTools", Enum.join(@dialog_tools, ",")]

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, value]

  defp permission_mode(nil), do: []
  defp permission_mode(mode), do: ["--permission-mode", mode]

  defp mcp_config(context) do
    %{mcpServers: %{joseph: %{command: context.cli, args: ["mcp"], env: context.env}}}
  end

  defp settings(context) do
    hooks =
      Map.new(@hooks, fn {event, signal} ->
        command = "#{shell_quote(context.cli)} signal #{signal}"
        {event, [%{hooks: [%{type: "command", command: command}]}]}
      end)

    hooks = Map.put(hooks, "PermissionRequest", [%{hooks: [permission_hook(context)]}])

    # The web app's terminal sends a wheel report for each line the wheel
    # moves. Claude Code would scroll up to six lines for a report that
    # comes soon after another, which made a trackpad run away, so its ramp
    # is turned off and it scrolls one line a report.
    %{
      hooks: Map.merge(hooks, dialog_hooks(context[:role])),
      wheelScrollAccelerationEnabled: false
    }
  end

  defp dialog_hooks(:coordinator), do: %{}

  # Should one of the dialog tools reach an agent after all, the call is
  # refused and the agent is given the reason, which lets it carry on.
  defp dialog_hooks(_role) do
    refusal = %{
      hookSpecificOutput: %{
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: @dialog_refusal
      }
    }

    command = "printf '%s\\n' #{shell_quote(Jason.encode!(refusal))}"

    %{
      "PreToolUse" => [
        %{matcher: Enum.join(@dialog_tools, "|"), hooks: [%{type: "command", command: command}]}
      ]
    }
  end

  # The hook waits for a person, so it is allowed a little longer than the
  # server allows a request before giving up on it.
  defp permission_hook(context) do
    allowed = Application.get_env(:joseph, :permission_timeout, :timer.hours(24))

    %{
      type: "command",
      command: "#{shell_quote(context.cli)} permission",
      timeout: div(allowed, 1000) + 60
    }
  end

  # The files hold the session's token, so only the owner may read them.
  defp write_json(context, name, data) do
    path = Path.join(context.runtime_dir, name)
    File.write!(path, Jason.encode!(data, pretty: true))
    File.chmod!(path, 0o600)
    path
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
