defmodule Joseph.Harness.Copilot do
  @moduledoc """
  Runs GitHub Copilot CLI (`copilot`) in tmux.

  Copilot is started in its interactive terminal UI, as Claude Code and
  Codex are, and nothing is written to the user's own Copilot settings.
  Each launch writes, in the session's runtime folder:

    * `mcp.json`, the joseph MCP server (`joseph mcp` with the session's
      token and socket), passed with `--additional-mcp-config`. The file
      holds the token, so only the owner may read it
    * a plugin, `plugin/`, passed with `--plugin-dir`, whose hooks run
      `joseph signal` at turn boundaries: `sessionStart` (`ready`),
      `userPromptSubmitted` (`turn_started`) and `agentStop`
      (`turn_ended`). Copilot has no flag for hooks of one session, and a
      plugin given on the command line is the way to add some without
      touching the user's files
    * `instructions/joseph.instructions.md`, the instructions, which
      Copilot reads into its system prompt from the folder named in
      `COPILOT_CUSTOM_INSTRUCTIONS_DIRS` (it reads only files ending
      `.instructions.md` there)

  The adapter chooses the session ID (`--session-id`), which is what
  `--resume` takes later.

  Copilot asks whether to trust a folder before it works in it, and keeps
  the answer in `trustedFolders` in its `config.json`, where a folder
  below a trusted one is trusted too. Before each launch the folder that
  holds the task's working directory (the workspaces, the scratch areas
  or the named workspaces) is put there (see
  `Joseph.Harness.Copilot.Trust`).

  ## Permissions

  Copilot's `permissionRequest` hook runs for every tool call, before
  Copilot's own rules, and says nothing of whether the call would have
  been allowed without asking, so it cannot pass on only the questions
  that need a person. The adapter does not use it. Workers run with the
  permissions in `:permissions`:

    * `"allow-tools"` (the default): `--allow-all-tools` and
      `--allow-all-urls`. Tools run without asking, and file access is
      still limited to the working directory, the system's temporary
      folder, the session's files folder, the attachments folder and, in a
      git worktree, the repository's git folder
    * `"allow-all"`: `--allow-all`, which asks about nothing
    * `"ask"`: Copilot's own rules (its "manual approval"); only the
      joseph tools are allowed outright

  Workers are also refused a force push, in every mode, unless
  `:block_force_push` is `false`: `--deny-tool` rules for a force flag
  written straight after `git push`, and a `preToolUse` hook that refuses
  a shell command with `git push` and `--force`, `-f`,
  `--force-with-lease`, `--force-if-includes` or a `+` refspec anywhere
  after it (Copilot's rules only match the start of a command).

  Whatever does reach a prompt on the screen sends a `notification` of
  type `permission_prompt`, whose hook runs `joseph permission copilot`.
  That opens a permission request on the server and waits for a person's
  answer in the web app; the server then answers the prompt on the screen
  (`answer_prompt/3`): Enter for its first answer, "Yes", or Escape for
  "No". A prompt with no notification, such as "Session in use", is found
  on the screen (`screen_waiting/1`) and reported as blocked.

  Every agent is launched with `--no-ask-user`, which takes away
  Copilot's question form: nobody sits at the terminal to answer it.

  Joseph's own agent (the role `:coordinator`) is launched with
  `--available-tools joseph`, which leaves it the joseph MCP server's tools
  and nothing else, and `--disable-builtin-mcps`.

  ## Turns that fail

  A request to the model that fails runs the `errorOccurred` hook, with
  `errorContext` `model_call`, after each try, and when Copilot gives up
  it writes a `session.error` to its log and runs no `agentStop`. So a
  failed request runs a small script that sends the signal `model_failed`
  a moment later, and again a few seconds after that; `signal/3` looks in
  the log and makes it `turn_failed` once the turn has ended in an error,
  and drops it while Copilot is still retrying.

  ## Models

  The models and efforts come from Copilot itself, through its headless
  server's `models.list` (see `Joseph.Harness.Copilot.Catalogue`). Copilot
  does not refuse a model it does not know (it goes on with its default),
  so a session may only name one in that list.

  Configuration, under `config :joseph, Joseph.Harness.Copilot`:

    * `:command` is the Copilot command (default `copilot`)
    * `:home` is Copilot's folder, when it is not `COPILOT_HOME` or
      `.copilot` in the home directory
    * `:models` and `:efforts` are the models and effort levels a session
      may ask for, in place of Copilot's own list
    * `:permissions` is how workers run (above)
    * `:block_force_push`, set to `false`, lets workers force push
    * `:trust`, set to `false`, leaves Copilot's trust prompt alone
    * `:args` are extra arguments added to every launch
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  alias Joseph.Harness.Copilot.{Catalogue, Screen, Transcript, Trust}
  alias Joseph.Harness.Tmux
  alias Joseph.Paths

  # Copilot hook events and the signal each one sends.
  @hooks [
    {"sessionStart", "ready"},
    {"userPromptSubmitted", "turn_started"},
    {"agentStop", "turn_ended"}
  ]

  # The notification types that mean Copilot waits for a person.
  @waiting ~w(permission_prompt elicitation_dialog elicitation_url_dialog user_input_requested)

  # How many lines from the end of the screen go into a report.
  @screen_lines 40

  @permissions ~w(allow-tools allow-all ask)

  # Copilot's own rules for a force push. A rule ending `:*` matches a
  # command that begins with what comes before it (checked with Copilot
  # CLI 1.0.108: `shell(git push -f:*)` refused `git push -f origin main`,
  # and `shell(git push --force)` without `:*` refused nothing), so they
  # catch only a force flag written straight after `push`. The
  # `preToolUse` hook (`force_push_hook/1`) catches the rest.
  @force_push_rules [
    "shell(git push --force:*)",
    "shell(git push --force-with-lease:*)",
    "shell(git push --force-if-includes:*)",
    "shell(git push -f:*)"
  ]

  # A shell command that runs `git push` with a force flag anywhere after
  # it (`--force`, `--force-with-lease`, `--force-if-includes`, `-f` alone
  # or among other short flags), or with a refspec that begins `+`, which
  # forces that one ref. It is matched with GNU grep -E against the hook's
  # input, which is JSON, so a token also ends at a quote or a backslash.
  @force_push ~S'(^|[^[:alnum:]_.-])git([[:space:]]+[^[:space:];&|"\]+)*[[:space:]]+push([[:space:]]+[^[:space:];&|"\]+)*[[:space:]]+(--force([=[:space:]"\]|-with-lease|-if-includes|$)|-[[:alnum:]]*f[[:alnum:]]*([[:space:]"\]|$)|\+[^[:space:]"\])'

  @force_push_refusal "Force pushes are switched off for Joseph's workers. Push without " <>
                        "--force, -f, --force-with-lease or a + refspec; if the push is " <>
                        "rejected, pull and rebase or merge, then push again. If the work " <>
                        "really needs a force push, ask with joseph-request_input."

  @worker_opening """
  Nobody reads this terminal: not the user and not Joseph. A reply you write here is seen \
  by nobody. What you find or do reaches someone only through a call to a joseph tool. In \
  this terminal the joseph tools are named joseph-complete_task, joseph-request_input, \
  joseph-fail_task and joseph-report_progress, and every turn of yours must end with one of \
  the first three.
  """

  @worker_closing """
  Before a turn of yours ends, check that you called joseph-complete_task, \
  joseph-request_input or joseph-fail_task in it, and if you did not, call one now: a reply \
  left in the terminal is never seen. In complete_task, put the result itself in outcome, not \
  an account of the work.
  """

  @brief_footer """
  ---
  From the Joseph server: nobody reads this terminal. End your turn by calling \
  joseph-complete_task with the result itself (the answer, figures, findings, links) in \
  outcome. If you need an answer first, call joseph-request_input; if you cannot finish, call \
  joseph-fail_task.\
  """

  @impl true
  def worker_instructions(_session, instructions) do
    @worker_opening <> "\n" <> instructions <> "\n" <> @worker_closing
  end

  @doc "The brief as a Copilot worker gets it, with the reporting rule after it."
  def brief(nil), do: nil
  def brief(brief), do: String.trim_trailing(brief) <> "\n\n" <> @brief_footer

  @impl true
  def start(session, brief, context) do
    native_id = Ecto.UUID.generate()
    brief = if context[:role] == :worker, do: brief(brief), else: brief

    with :ok <- launch(session, ["--session-id", native_id], brief, context) do
      {:ok, native_id}
    end
  end

  @impl true
  def resume(%{native_session_id: native_id} = session, input, context)
      when is_binary(native_id) do
    case Ecto.UUID.cast(native_id) do
      {:ok, id} -> launch(session, ["--resume", id], input, context)
      :error -> {:error, :no_native_session_id}
    end
  end

  def resume(_session, _input, _context), do: {:error, :no_native_session_id}

  @impl true
  def send(session, input) do
    Tmux.submit(session, input, Paths.session_dir(:runtime, session.id))
  end

  # Copilot queues a message typed while it works and gives it to the
  # agent. It is typed only when the prompt is on the screen and empty;
  # in a dialog the Enter that sends it would answer the dialog.
  @impl true
  def interject(session, input) do
    case Tmux.capture(session, escapes: true) do
      {:ok, screen} ->
        case Screen.state(screen) do
          :prompt -> send(session, input)
          other -> {:hold, other}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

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

  @impl true
  def screen(session) do
    case Tmux.capture(session, escapes: true) do
      {:ok, screen} ->
        text =
          screen
          |> Screen.plain()
          |> String.split("\n")
          |> Enum.map(&String.trim_trailing/1)
          |> Enum.join("\n")
          |> String.trim("\n")

        {:ok, %{text: text, state: Atom.to_string(Screen.state(screen))}}

      {:error, _reason} ->
        {:error, :gone}
    end
  end

  @impl true
  def screen_waiting(session) do
    case Tmux.capture(session, escapes: true) do
      {:ok, screen} -> Screen.waiting(screen)
      {:error, _reason} -> nil
    end
  end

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

  # Copilot animates its "Working" line for as long as a turn runs.
  @impl true
  def last_output(session), do: Tmux.last_output(session)

  @impl true
  def waiting_at(_session, %{"notification_type" => type} = data) when type in @waiting do
    message =
      [data["title"], data["message"]] |> Enum.filter(&is_binary/1) |> Enum.join(": ")

    %{kind: type, message: message}
  end

  def waiting_at(_session, _data), do: nil

  @doc """
  Answers a permission prompt on the screen, once a person has decided the
  request `request` (what `joseph permission copilot` sent) with
  `decision`. It is typed only while the screen shows a dialog that names
  what the request named, so that an answer never lands in a later
  dialog or in the prompt: Enter takes the dialog's first answer, "Yes",
  and Escape is its "No".
  """
  @impl true
  def answer_prompt(session, request, %{} = decision) do
    with {:ok, screen} <- Tmux.capture(session, escapes: true),
         %{kind: "approval_prompt"} <- Screen.waiting(screen),
         true <- names?(screen, request) do
      case decision["behavior"] || decision[:behavior] do
        "allow" -> Tmux.send_key(session, "Enter")
        _ -> Tmux.send_key(session, "Escape")
      end
    else
      _ -> {:error, :no_prompt}
    end
  end

  # Whether the dialog on the screen is about what the notification named:
  # the part of its message after the first colon, such as a path, with
  # every space and box line taken out, since a long one wraps.
  defp names?(screen, request) do
    message = get_in(request, ["tool_input", "message"]) || ""

    subject =
      case String.split(message, ": ", parts: 2) do
        [_title, subject] -> subject
        [subject] -> subject
      end

    squash = &String.replace(&1, ~r/[\s│]/u, "")
    subject = squash.(subject)
    subject != "" and String.contains?(squash.(Screen.plain(screen)), subject)
  end

  @impl true
  def options do
    config = Application.get_env(:joseph, __MODULE__, [])

    catalogue =
      case {Keyword.get(config, :models), Keyword.get(config, :efforts)} do
        {models, efforts} when is_list(models) and models != [] and is_list(efforts) -> []
        _ -> Catalogue.models()
      end

    models =
      case Keyword.get(config, :models) do
        models when is_list(models) and models != [] -> models
        _ -> Enum.map(catalogue, & &1.id)
      end

    efforts =
      case Keyword.get(config, :efforts) do
        efforts when is_list(efforts) and efforts != [] ->
          efforts

        _ ->
          known = Enum.flat_map(catalogue, & &1.efforts)
          Enum.filter(~w(none minimal low medium high xhigh max), &(&1 in known))
      end

    %{models: models, efforts: efforts}
  end

  @impl true
  def in_use(session, _data), do: Transcript.in_use(session)

  # `agentStop` does not give the reply, so it is read from the log.
  @impl true
  def last_message(session, _data), do: Transcript.last_message(session)

  # A failed request to the model is a failed turn once the log says the
  # turn ended in an error. While Copilot retries it means nothing.
  @impl true
  def signal(session, "model_failed", data) do
    with true <- session.status in ["starting", "running"],
         {:failed, failure} <- Transcript.turn_outcome(session) do
      message = failure.message || get_in(data || %{}, ["error", "message"])

      {:ok, "turn_failed",
       %{
         "error" => failure.error,
         "message" => message,
         # What Joseph's conversation is shown of a turn that failed.
         "last_assistant_message" => message
       }}
    else
      _ -> :ignore
    end
  end

  def signal(_session, event, data), do: {:ok, event, data}

  @impl true
  def turn_failure(_session, data) do
    %{error: data["error"], message: data["message"]}
  end

  defp launch(session, session_args, prompt, context) do
    config = Application.get_env(:joseph, __MODULE__, [])
    command = Keyword.get(config, :command, "copilot")
    mcp_file = write_json(context, "mcp.json", mcp_config(context))
    plugin_dir = write_plugin(context)
    instructions_dir = write_instructions(context)

    argv =
      [command] ++
        session_args ++
        [
          "--no-auto-update",
          "--plugin-dir",
          plugin_dir,
          "--additional-mcp-config",
          "@" <> mcp_file,
          "--no-ask-user"
        ] ++
        flag("--model", Map.get(session, :model)) ++
        flag("--reasoning-effort", Map.get(session, :effort)) ++
        role_args(context[:role], config, context) ++
        Keyword.get(config, :args, []) ++
        if(prompt, do: ["--interactive=" <> prompt], else: [])

    with :ok <- trust(config, context) do
      Tmux.start(
        session,
        launcher(context, argv),
        context.cwd,
        launch_env(context, instructions_dir)
      )
    end
  end

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, value]

  # Joseph's agent has the server's tools and nothing else.
  defp role_args(:coordinator, _config, _context) do
    ["--available-tools", "joseph", "--allow-all-tools", "--disable-builtin-mcps"]
  end

  defp role_args(_role, config, context) do
    dirs = Enum.flat_map(readable(context), &["--add-dir", &1])

    deny =
      if block_force_push?(config),
        do: Enum.flat_map(@force_push_rules, &["--deny-tool", &1]),
        else: []

    case permissions(config) do
      "allow-all" -> ["--allow-all"] ++ deny
      "ask" -> ["--allow-tool", "joseph"] ++ deny ++ dirs
      "allow-tools" -> ["--allow-all-tools", "--allow-all-urls"] ++ deny ++ dirs
    end
  end

  @doc "Whether workers are kept from force pushes (`:block_force_push`, on by default)."
  def block_force_push?(config \\ Application.get_env(:joseph, __MODULE__, [])) do
    Keyword.get(config, :block_force_push, true) != false
  end

  @doc "How workers run: one of #{Enum.join(@permissions, ", ")}."
  def permissions(config \\ Application.get_env(:joseph, __MODULE__, [])) do
    case Keyword.get(config, :permissions) do
      value when value in @permissions -> value
      _ -> "allow-tools"
    end
  end

  # Besides the working directory and the temporary folder, a worker
  # reaches its files folder, the files the user attached and, in a git
  # worktree, the repository's git folder, where commits go.
  defp readable(context) do
    files = context.env["JOSEPH_FILES_DIR"]
    if files, do: File.mkdir_p(files)

    uploads =
      try do
        Paths.get(:uploads)
      rescue
        _ -> nil
      end

    [files, uploads, git_dir(context.cwd)]
    |> Enum.filter(&(is_binary(&1) and File.dir?(&1)))
    |> Enum.uniq()
  end

  defp git_dir(cwd) do
    if File.exists?(Path.join(cwd, ".git")) do
      case Joseph.Command.run("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"],
             cd: cwd,
             stderr_to_stdout: true,
             timeout: 10_000
           ) do
        {dir, 0} -> String.trim(dir)
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  # The instructions are read from the folder this names, ahead of any the
  # user has named there.
  defp launch_env(context, instructions_dir) do
    dirs =
      case System.get_env("COPILOT_CUSTOM_INSTRUCTIONS_DIRS") do
        value when value in [nil, ""] -> instructions_dir
        value -> instructions_dir <> "," <> value
      end

    Map.put(context.env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", dirs)
  end

  defp trust(config, context) do
    if Keyword.get(config, :trust, true) do
      Trust.ensure(trust_dir(context), Keyword.get(config, :config_file, Trust.config_file()))
    else
      :ok
    end
  end

  # The location that holds the working directory, so that one entry
  # covers every task there; failing that, the working directory itself.
  defp trust_dir(context) do
    roots =
      for root <- [
            safe(fn -> Paths.get(:workspaces) end),
            safe(fn -> Paths.get(:scratch) end),
            safe(fn -> Joseph.Vault.dir(:workspaces) end)
          ],
          is_binary(root),
          do: Path.expand(root)

    cwd = Path.expand(context.cwd)
    Enum.find(roots, cwd, &(cwd == &1 or String.starts_with?(cwd, &1 <> "/")))
  end

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  end

  defp mcp_config(context) do
    %{
      mcpServers: %{
        joseph: %{
          type: "local",
          command: context.cli,
          args: ["mcp"],
          env: context.env,
          tools: ["*"]
        }
      }
    }
  end

  defp write_instructions(context) do
    dir = Path.join(context.runtime_dir, "instructions")
    File.mkdir_p!(dir)
    path = Path.join(dir, "joseph.instructions.md")
    File.write!(path, context.instructions)
    File.chmod!(path, 0o600)
    dir
  end

  # The plugin that carries the hooks. Its name is what Copilot shows in
  # its list of what it loaded.
  defp write_plugin(context) do
    dir = Path.join(context.runtime_dir, "plugin")
    File.mkdir_p!(Path.join(dir, ".plugin"))
    File.mkdir_p!(Path.join(dir, "hooks"))

    File.write!(
      Path.join([dir, ".plugin", "plugin.json"]),
      Jason.encode!(
        %{
          name: "joseph",
          description: "Tells the Joseph server where this agent's turns begin and end.",
          version: "1.0.0",
          hooks: "hooks/hooks.json"
        },
        pretty: true
      )
    )

    File.write!(
      Path.join([dir, "hooks", "hooks.json"]),
      Jason.encode!(%{version: 1, hooks: hooks(context)}, pretty: true)
    )

    dir
  end

  defp hooks(context) do
    config = Application.get_env(:joseph, __MODULE__, [])

    if context[:role] != :coordinator and block_force_push?(config),
      do: Map.put(base_hooks(context), "preToolUse", [force_push_hook(context)]),
      else: base_hooks(context)
  end

  defp base_hooks(context) do
    cli = shell_quote(context.cli)
    allowed = Application.get_env(:joseph, :permission_timeout, :timer.hours(24))
    failed_hook = write_failed_hook(context)

    signals =
      for {event, signal} <- @hooks, into: %{} do
        {event, [%{type: "command", bash: "#{cli} signal #{signal}", timeoutSec: 60}]}
      end

    Map.merge(signals, %{
      # A notification that Copilot waits at a permission prompt becomes a
      # permission request, which waits for a person; any other is passed
      # on as a notification. Copilot does not wait for this hook.
      "notification" => [
        %{type: "command", bash: "#{cli} permission copilot", timeoutSec: div(allowed, 1000) + 60}
      ],
      "errorOccurred" => [
        %{type: "command", bash: "sh #{shell_quote(failed_hook)}", timeoutSec: 30}
      ]
    })
  end

  # Copilot runs `preToolUse` before every tool call and refuses the call
  # when the hook fails, so the script always exits 0, says nothing about
  # a call it lets through, and is plain sh and grep so as to be quick.
  defp force_push_hook(context) do
    path = Path.join(context.runtime_dir, "force-push.sh")
    File.write!(path, force_push_script())
    File.chmod!(path, 0o600)
    %{type: "command", bash: "sh #{shell_quote(path)}", timeoutSec: 30}
  end

  @doc """
  The `preToolUse` script that refuses a force push, for a shell tool
  call (`bash`, `write_bash`, `shell` or `powershell`) whose input matches
  the pattern above.
  """
  def force_push_script do
    refusal =
      Jason.encode!(%{
        permissionDecision: "deny",
        permissionDecisionReason: @force_push_refusal
      })

    """
    input=$(cat)
    case "$input" in
      *'"toolName":"bash"'* | *'"toolName":"write_bash"'* | *'"toolName":"shell"'* | *'"toolName":"powershell"'*)
        if printf '%s' "$input" | grep -Eq #{shell_quote(@force_push)}; then
          printf '%s\\n' #{shell_quote(refusal)}
        fi
        ;;
    esac
    exit 0
    """
  end

  # Copilot runs `errorOccurred` after each failed try of a request, so
  # the script passes on only a failed request to the model, and in the
  # background, after Copilot has had time to give up and write the end of
  # the turn. The second try is for a slow one.
  defp write_failed_hook(context) do
    path = Path.join(context.runtime_dir, "model-failed.sh")
    cli = shell_quote(context.cli)

    File.write!(path, """
    input=$(cat)
    case "$input" in
      *'"errorContext":"model_call"'*)
        (
          sleep 2
          printf '%s' "$input" | #{cli} signal model_failed
          sleep 8
          printf '%s' "$input" | #{cli} signal model_failed
        ) >/dev/null 2>&1 &
        ;;
    esac
    exit 0
    """)

    File.chmod!(path, 0o600)
    path
  end

  # The command goes in a file, as Claude Code's does, because tmux
  # refuses a long one.
  defp launcher(context, argv) do
    path = Path.join(context.runtime_dir, "launch.sh")
    File.write!(path, "exec " <> Enum.map_join(argv, " ", &shell_quote/1) <> "\n")
    File.chmod!(path, 0o600)
    [System.find_executable("sh") || "/bin/sh", path]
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
