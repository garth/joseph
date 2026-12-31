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

  The tools of the policy's connectors are checked before that, by a
  `PreToolUse` hook that runs `joseph permission gate` for every call to
  one and refuses it unless the server allows it. Claude Code waits for
  every hook of that event and lets a refusal stand over whatever else
  would allow the call, which a `PermissionRequest` hook cannot count on:
  of several, the first to answer decides. The hook is set to refuse when
  it fails or runs out of time, and the settings keep hooks switched on
  whatever the task folder's own settings say.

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

  A `Notification` whose type says Claude Code is waiting for a person (a
  permission prompt the `PermissionRequest` hook did not settle, or a
  form an MCP server put up) is what `waiting_at/2` picks out, and
  `screen_tail/1` gives the screen, whose end goes with it.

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

  alias Joseph.Harness.ClaudeCode.{Login, Managed, Screen, Transcript, Trust, UserSettings}
  alias Joseph.Harness.Tmux
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  # Claude Code hook events and the signal each one sends.
  @hooks %{
    "SessionStart" => "ready",
    "UserPromptSubmit" => "turn_started",
    "Stop" => "turn_ended",
    "StopFailure" => "turn_failed",
    "Notification" => "notification"
  }

  # Tools that put a dialog on the screen and wait for a person.
  @dialog_tools ~w(AskUserQuestion EnterPlanMode ExitPlanMode)

  @dialog_refusal "Nobody is at this terminal to answer a dialog, so this tool is switched " <>
                    "off in Joseph. To ask a question or get a decision, call the joseph " <>
                    "request_input tool with the whole question and the choices. To show a " <>
                    "plan, put it in request_input or report_progress."

  # The notification types that mean Claude Code waits for a person.
  @waiting ~w(permission_prompt elicitation_dialog elicitation_url_dialog agent_needs_input)

  @impl true
  def start(session, brief, context) do
    native_id = Ecto.UUID.generate()
    context = Map.put(context, :native_session_id, native_id)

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
  def send(session, input, opts \\ []) do
    state = if opts[:check], do: &(&1 |> Screen.without_suggestion() |> Screen.state())
    dir = Paths.session_dir(:runtime, session.id)
    Tmux.submit(session, input, dir, state: state, typing: opts[:typing])
  end

  # Claude Code takes a message typed while it works and reads it at its
  # next step. The message is typed only when the prompt is on the screen
  # and empty; in a dialog the Enter that sends it would answer the dialog.
  @impl true
  def interject(session, input, opts \\ []) do
    with {:ok, screen} <- Tmux.capture(session) do
      case Screen.state(screen) do
        :prompt -> send(session, input, opts)
        other -> {:hold, other}
      end
    end
  end

  @impl true
  def interrupt(session), do: Tmux.send_key(session, "Escape")

  # The MCP file holds the session's token, and is written again at resume.
  @impl true
  def stop(session), do: Tmux.stop(session, ["mcp.json"])

  @impl true
  def status(session), do: Tmux.status(session)

  @impl true
  def capabilities,
    do: %{mcp: true, resume: true, structured_output: false, mid_turn_input: true, sandbox: true}

  @user_files ~w(CLAUDE.md rules skills commands agents)

  @doc """
  What an agent needs of the user's inside the sandbox
  (`c:Joseph.Harness.sandbox_needs/0`): the sign-in, and the user's own
  instructions and skills.

  The sign-in is the folder Claude Code keeps it in when that is a
  folder of its own (`login_dir/0`), to write to, since Claude Code
  renews the sign-in there. The folder is given only when it passes
  `Joseph.Harness.ClaudeCode.Login.check/1`: a private folder apart from
  everything else, with a usable sign-in in it. One that fails is
  `{:error, :no_claude_login}`, with the cause in the log, and the token
  is not tried in its place. With no folder set, the sign-in is a token
  from `:claude_token_file` under `config :joseph, Joseph.Sandbox`,
  which `launch_env/1` puts in the agent's environment. With neither the
  answer is `{:error, :no_claude_login}`.

  The instructions (`CLAUDE.md` and `rules`), the skills, commands and
  agents are those in the user's `~/.claude`, each mounted to read at its
  own path, so the user's standing rules hold in the sandbox and nothing
  in it can change them. The user's `settings.json` is not among them: it
  can hold keys, in its `env` and in the commands of its hooks. Its deny
  and ask rules, auto mode rules and attribution setting go into the
  settings file the server passes at the start
  (`Joseph.Harness.ClaudeCode.UserSettings`), and the user's own hooks do
  not run inside. When those rules cannot be read the answer is
  `{:error, :claude_settings}`.
  """
  @impl true
  def sandbox_needs do
    with {:ok, login} <- sandbox_login(),
         {:ok, _rules} <- UserSettings.read() do
      folder = Path.join(Joseph.Sandbox.user_home(), ".claude")

      files =
        for name <- @user_files, path = Path.join(folder, name), File.exists?(path), do: path

      case login do
        {:folder, dir} -> {:ok, %{read: files, write: [dir]}}
        {:token, _token} -> {:ok, %{read: files}}
      end
    end
  end

  @doc """
  The folder Claude Code keeps its sign-in in, when the server is told
  of one (`config :joseph, :claude_login_dir`, from
  `JOSEPH_CLAUDE_LOGIN_DIR`), or `nil`: the sign-in is then in Claude
  Code's own folder, among its conversations.

  With it, every agent the server starts is told to keep its sign-in
  there (`CLAUDE_SECURESTORAGE_CONFIG_DIR`), in the sandbox or not, so
  that all of them renew the one sign-in in the one place.
  """
  def login_dir do
    case Application.get_env(:joseph, :claude_login_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  defp sandbox_login do
    case login_dir() do
      nil ->
        with {:ok, token} <- sandbox_token(), do: {:ok, {:token, token}}

      # Every sandboxed task writes to this folder, so it is given only
      # when it is a private folder of the sign-in's own with a usable
      # sign-in in it (`Joseph.Harness.ClaudeCode.Login`).
      dir ->
        with {:ok, path} <- Login.check(dir), do: {:ok, {:folder, path}}
    end
  end

  # The token `claude setup-token` makes.
  defp sandbox_token do
    with :error <- Joseph.Sandbox.token(:claude_token_file), do: {:error, :no_claude_login}
  end

  @impl true
  def transcript(session, opts), do: Transcript.read(session, opts)

  # The screen is what a person attached to the terminal would see, which
  # is where a permission prompt or a question shows and the transcript
  # has nothing.
  @impl true
  def screen(session) do
    # The text is read with wrapped lines whole, for the masking, and the
    # state from the rows as they show.
    with {:ok, screen} <- Tmux.capture(session),
         {:ok, joined} <- Tmux.capture(session, join: true) do
      text =
        joined
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.join("\n")
        |> String.trim("\n")

      {:ok, %{text: text, state: Atom.to_string(Screen.state(screen))}}
    else
      {:error, _reason} -> {:error, :gone}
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
    reply = last_reply(session, data)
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
  # gives is used only when that finds nothing, and never for a session
  # that has closed, whose hooks anyone holding its token can send.
  defp transcript_path(session, data) do
    case Transcript.path(session) do
      {:ok, path} ->
        path

      # The path a sandboxed agent gives is one in its own view.
      _ ->
        unless Session.closed?(session) or Map.get(session, :sandbox, false),
          do: data["transcript_path"]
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
    case Tmux.capture(session, join: true) do
      {:ok, screen} ->
        screen
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")

      _ ->
        nil
    end
  end

  # How much of the end of a transcript is searched for the last reply.
  @tail 256 * 1024

  # The model and effort of the last reply in the session's transcript.
  # An agent in the sandbox can change what is at its transcript's path,
  # so the end of it is read from the file `Transcript.tail/2` opens.
  defp last_reply(%Session{sandbox: true} = session, _data) do
    case Transcript.tail(session, @tail) do
      {:ok, tail} -> last_reply_in(tail)
      _ -> %{}
    end
  end

  defp last_reply(session, data), do: last_reply(transcript_path(session, data))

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

  # The connectors' gate is written at every launch, a resume included.
  # When the policy cannot be read and the last one that could be read
  # named connectors, nobody knows which tools have to ask, so nothing is
  # launched: a new task fails with what is wrong, and a message to one
  # that has to be resumed waits (`Joseph.Sessions.Server`).
  defp launch(session, session_args, prompt, context) do
    with {:ok, connectors} <- connectors(context),
         :ok <- if(connectors == [], do: :ok, else: Managed.check()),
         {:ok, rules} <- user_rules(context) do
      settings = context |> settings(connectors) |> with_rules(rules)
      launch(session, session_args, prompt, context, settings)
    end
  end

  # Joseph's own agent has no MCP server but the server's, so it needs no
  # gate and starts whatever state the policy is in.
  defp connectors(%{role: :coordinator}), do: {:ok, []}
  defp connectors(%{connectors: connectors}), do: connectors

  # An agent outside the sandbox reads the user's settings file itself. One
  # inside gets the user's rules from the server, read again at each start.
  defp user_rules(%{sandbox: %Joseph.Sandbox{}}) do
    with {:error, reason} <- UserSettings.read(), do: {:error, {:sandbox, reason}}
  end

  defp user_rules(_context), do: {:ok, %{}}

  # Where both say something, the server's own stands.
  defp with_rules(settings, rules) when rules == %{}, do: settings

  defp with_rules(settings, rules),
    do: Map.merge(rules, Map.new(settings, fn {key, value} -> {to_string(key), value} end))

  defp launch(session, session_args, prompt, context, settings) do
    config = Application.get_env(:joseph, __MODULE__, [])
    mcp_file = write_json(context, "mcp.json", mcp_config(context))
    settings_file = write_json(context, "settings.json", settings)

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

    with {:ok, env} <- launch_env(context),
         :ok <- trust(config, context) do
      Tmux.start(session, Tmux.launcher(context.runtime_dir, argv, env, context), context.cwd)
    end
  end

  # An agent in the sandbox (`Joseph.Sandbox`) has a home of its own with
  # no sign-in in it. It uses the sign-in's own folder, which is mounted
  # there, or failing that a token from its environment, which the server
  # reads from a file at each start. Its home holds no memory worth
  # keeping, so Claude Code's auto memory is off there. With no sign-in
  # there is no agent: it would sit at a login screen.
  defp launch_env(%{sandbox: %Joseph.Sandbox{}} = context) do
    case sandbox_login() do
      # The folder is named as it was checked and mounted.
      {:ok, {:folder, dir}} ->
        {:ok,
         Map.merge(context.env, %{
           "CLAUDE_SECURESTORAGE_CONFIG_DIR" => dir,
           "CLAUDE_CODE_DISABLE_AUTO_MEMORY" => "1"
         })}

      {:ok, {:token, token}} ->
        {:ok,
         Map.merge(context.env, %{
           "CLAUDE_CODE_OAUTH_TOKEN" => token,
           "CLAUDE_CODE_DISABLE_AUTO_MEMORY" => "1"
         })}

      {:error, reason} ->
        {:error, {:sandbox, reason}}
    end
  end

  # While Joseph's own memory is on, Claude Code's auto memory is off for
  # Joseph's agent, so that it has one memory and that one is the
  # server's. The variable wins over any settings file. Workers keep
  # Claude Code's memory as it is.
  defp launch_env(%{role: :coordinator, memory: true} = context),
    do: {:ok, context.env |> login_env() |> Map.put("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")}

  defp launch_env(context), do: {:ok, login_env(context.env)}

  defp login_env(env) do
    case login_dir() do
      nil -> env
      dir -> Map.put(env, "CLAUDE_SECURESTORAGE_CONFIG_DIR", dir)
    end
  end

  # The state file of an agent in the sandbox is the one in its own home.
  defp trust(_config, %{sandbox: %Joseph.Sandbox{home: home}} = context) do
    with {:error, _reason} <- Trust.seed(context.trust_dir, Path.join(home, ".claude.json")),
         do: {:error, {:sandbox, {:home, :claude_config}}}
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

  defp settings(context, connectors) do
    hooks =
      Map.new(@hooks, fn {event, signal} ->
        command = "#{shell_quote(context.cli)} signal #{signal}"
        {event, [%{hooks: [%{type: "command", command: command}]}]}
      end)

    hooks = Map.put(hooks, "PermissionRequest", [%{hooks: [permission_hook(context, "")]}])

    hooks =
      case dialog_hooks(context[:role]) ++ gate(context, connectors) do
        [] -> hooks
        before -> Map.put(hooks, "PreToolUse", before)
      end

    hooks = sent_check(hooks, context, connectors)

    # The web app's terminal sends a wheel report for each line the wheel
    # moves. Claude Code would scroll up to six lines for a report that
    # comes soon after another, which made a trackpad run away, so its ramp
    # is turned off and it scrolls one line a report.
    %{hooks: hooks, wheelScrollAccelerationEnabled: false}
    |> keep_hooks(connectors)
    |> status_line(context)
  end

  # A gate on every tool of the policy's connectors
  # (`Joseph.Policy.connector/2`): a `PreToolUse` hook that runs
  # `joseph permission gate`, which answers with the server's decision
  # and refuses when it has none. Claude Code runs every hook that matches a
  # call and waits for them all, and a refusal from one stands whatever
  # another hook or a saved rule allows, in every permission mode, auto
  # and bypassPermissions included. So the call waits here for the person,
  # and the server lets the tools that only read through. Once the hook
  # has allowed a call Claude Code asks nothing more, unless a rule in its
  # own settings says `ask`. The pattern names the servers and not their
  # tools, so that a tool the policy has never heard of asks as well. It
  # takes in every connector of the person's claude.ai account, listed or
  # not, so that one added or renamed there asks until it is listed.
  #
  # `Managed` looks at what the machine's managed settings mean for the
  # gate. After the call a second hook, `joseph permission sent`, tells the
  # server what was sent, for it to compare (`Joseph.Tasks.SentCheck`).
  #
  # Claude Code runs a call whose hook failed or ran out of time, unless
  # the hook says `onFailure: "block"`. The hook is allowed a little
  # longer than the server allows a request, so it is the server that
  # gives up first, with words for the agent.
  defp gate(_context, []), do: []

  defp gate(context, connectors) do
    hook = Map.put(permission_hook(context, " gate"), :onFailure, "block")
    [%{matcher: gated(connectors), hooks: [hook]}]
  end

  defp gated(connectors),
    do: "^mcp__(#{Enum.map_join(connectors, "|", & &1.server)}|claude_ai_.*)__.*"

  # The agent waits for this hook, because Claude Code drops one that runs
  # in the background when it exits.
  defp sent_check(hooks, _context, []), do: hooks

  defp sent_check(hooks, context, connectors) do
    command = "#{shell_quote(context.cli)} permission sent"
    check = [%{matcher: gated(connectors), hooks: [%{type: "command", command: command}]}]
    Map.merge(hooks, %{"PostToolUse" => check, "PostToolUseFailure" => check})
  end

  # A settings file in the task's folder can turn every hook off, the
  # gate included. This file is given on the command line, which comes
  # before the folder's files, so saying here that hooks stay on settles
  # it. Without connectors nothing is said, and the folder's choice stands
  # as it always did.
  defp keep_hooks(settings, []), do: settings
  defp keep_hooks(settings, _connectors), do: Map.put(settings, :disableAllHooks, false)

  # Claude Code gives the plan's five-hour and weekly usage only to a
  # status line command, so every agent gets one that saves it in the
  # session's runtime folder for `Joseph.Usage.ClaudeCode` and prints
  # nothing. It takes the place of the user's own status line for these
  # agents. Without jq there is none, and the usage panel and
  # `get_usage` say so (`Joseph.Usage.current/1`).
  # An agent in the sandbox has none: the command writes into the
  # session's runtime folder, which the agent may only read there.
  defp status_line(settings, %{sandbox: %Joseph.Sandbox{}}), do: settings

  defp status_line(settings, context) do
    command =
      if Joseph.Usage.enabled?(),
        do: Joseph.Usage.ClaudeCode.status_line_command(context.runtime_dir)

    if command,
      do: Map.put(settings, :statusLine, %{type: "command", command: command}),
      else: settings
  end

  defp dialog_hooks(:coordinator), do: []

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

    [%{matcher: Enum.join(@dialog_tools, "|"), hooks: [%{type: "command", command: command}]}]
  end

  # The hook waits for a person, so it is allowed a little longer than the
  # server allows a request before giving up on it.
  defp permission_hook(context, form) do
    allowed = Application.get_env(:joseph, :permission_timeout, :timer.hours(24))

    %{
      type: "command",
      command: "#{shell_quote(context.cli)} permission#{form}",
      timeout: div(allowed, 1000) + 60
    }
  end

  # The files hold the session's token, so only the owner may read them.
  defp write_json(context, name, data) do
    path = Path.join(context.runtime_dir, name)
    Joseph.PrivateFile.write!(path, Jason.encode!(data, pretty: true))
    path
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
