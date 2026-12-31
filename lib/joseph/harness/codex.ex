defmodule Joseph.Harness.Codex do
  @moduledoc """
  Runs OpenAI's Codex CLI in tmux.

  Codex is started in its interactive terminal UI, as Claude Code is, and
  everything Joseph needs is passed on the command line as `-c`
  overrides (see `Joseph.Harness.Codex.Config`), so nothing is written to
  the user's own Codex configuration:

    * the joseph MCP server, `joseph mcp`, whose tools need no approval.
      It is given the session's token and socket by name (`env_vars`), from
      the environment tmux starts Codex with, so the token is never on a
      command line
    * hooks that run `joseph signal` at turn boundaries: `SessionStart`
      (`ready`), `UserPromptSubmit` (`turn_started`) and `Stop`
      (`turn_ended`), and `PermissionRequest`, which runs
      `joseph permission` as Claude Code's hook of that name does.
      Codex runs hooks it has not been told to trust only with
      `--dangerously-bypass-hook-trust`, so the adapter passes that flag
    * the instructions, as `developer_instructions`
    * the working directory, and nothing else, marked as trusted for this
      launch, so Codex does not stop at "Trust this folder?"
    * `--no-daemon`, so that the agent, its hooks and its MCP server all
      run in the tmux session with the session's environment, and end
      with it

  Codex chooses its own thread ID, and reports it with every hook. The
  adapter starts a session with a provisional ID (`pending-` and a UUID)
  and `native_session_id/2` gives the real one from the first hook, which
  is what `codex resume` takes later.

  A turn that fails, on a usage limit, a rate limit or a model the
  account cannot use, runs no `Stop` hook. Codex does run
  `PostModelRequest` after each request to the model, with `status`
  `failed` and the error, and retries some errors before it gives up. So
  a failed request runs a small script that waits a moment and sends the
  signal `model_failed` (twice, a few seconds apart, in the background).
  `signal/3` looks in the rollout for the end of that turn: if the turn
  ended in an error it becomes `turn_failed`, with Codex's kind of error
  (`codex_error_info`) and its text; while Codex is still retrying it is
  dropped.

  Workers run in Codex's `workspace-write` sandbox with network access,
  and with the session's files folder and, in a git worktree, the
  repository's git folder writable too. Approvals are `on-request` and
  are decided by Codex's automatic reviewer (`approvals_reviewer =
  "auto_review"`), Codex's counterpart of Claude Code's `auto` mode. What
  still reaches a person goes to the server through the `PermissionRequest`
  hook. All of this can be changed in the configuration below.

  Joseph's own agent (the role `:coordinator`) runs in the `read-only`
  sandbox with approvals `never`, Codex's shell, web search, image,
  browser, app and subagent tools switched off, and no MCP server but
  Joseph's own that the adapter adds.

  A message for an agent in the middle of a turn is typed into its prompt
  (`interject/2`), and Codex gives it to the agent at its next step. It is
  held back while the screen shows anything but the empty prompt (see
  `Joseph.Harness.Codex.Screen`).

  Codex has no hook for a prompt it puts up in its terminal, such as an
  approval it asks a person for, the question about trusting a folder or
  its sign-in screen. `screen_waiting/1` reads the screen for one, and the
  server asks it on its regular check of a session in a turn, so a worker
  stopped at one is reported as blocked within seconds.

  What is in use is read from the last `turn_context` in the rollout,
  where Codex writes the model and the effort of each turn. With no
  effort there, the model's default effort from Codex's model catalogue
  is in use.

  Configuration, under `config :joseph, Joseph.Harness.Codex`:

    * `:command` is the Codex command (default `codex`)
    * `:home` is Codex's folder, when it is not `CODEX_HOME` or `.codex`
      in the home directory
    * `:models` are the model names a session may ask for. Without it,
      they are the models Codex's own catalogue lists for the account
      (`models_cache.json`). A name beginning `gpt-` or `codex-` is always
      allowed, since Codex checks it at the first turn
    * `:efforts` are the effort levels a session may ask for. Without it,
      the levels the catalogue's models take, or `low`, `medium`, `high`
      and `xhigh`
    * `:sandbox` (default `workspace-write`), `:approval_policy` (default
      `on-request`), `:approvals_reviewer` (default `auto_review`; `nil`
      leaves it to Codex) and `:network_access` (default `true`) are for
      workers
    * `:args` are extra arguments added to every launch

  A task in the sandbox (`Joseph.Sandbox`) has a Codex folder of its own,
  in its own home, with its rollouts, and the sign-in from a folder the
  sandboxed agents share (`sandbox_needs/0`, `login_dir/0`). Codex's own
  sandbox still runs inside it, with the same arguments.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  alias Joseph.Harness.ClaudeCode.Login
  alias Joseph.Harness.Codex.{Config, Screen, Transcript}
  alias Joseph.Harness.Tmux
  alias Joseph.Paths

  # Codex hook events and the signal each one sends.
  @hooks %{
    "SessionStart" => "ready",
    "UserPromptSubmit" => "turn_started",
    "Stop" => "turn_ended"
  }

  # Codex's own tools that Joseph's agent is not given.
  @coordinator_features ~w(shell_tool unified_exec apps browser_use browser_use_external
                           computer_use image_generation in_app_browser multi_agent plugins
                           view_image goals tool_suggest skill_mcp_dependency_install
                           memories)

  # The prefix of the provisional ID a session has until Codex reports its own.
  @pending "pending-"

  # Codex models were seen to answer a brief in the terminal and end the
  # turn without a joseph tool, and when reminded, to put an account of
  # the work in complete_task's outcome in place of the result. Inside
  # Codex the joseph tools are nested in its `exec` tool and may be left
  # out of its description, so the rules are said at the start and again
  # at the end of the instructions, with the calls written out, and once
  # more after the brief.
  @worker_opening """
  Nobody reads this terminal: not the user and not Joseph. A reply you \
  write here is seen by nobody. What you find or do reaches someone only through a call to \
  a joseph tool, and every turn of yours must make one of these four calls, in the exec \
  tool:

      await tools.mcp__joseph__complete_task({outcome: "..."})   // the work is done
      await tools.mcp__joseph__request_input({question: "..."})  // you need an answer first
      await tools.mcp__joseph__fail_task({reason: "..."})        // you cannot finish
      await tools.mcp__joseph__report_waiting({reason: "...", minutes: 60})  // you wait for something that is not a person

  The tools for linked tasks are called the same way:

      await tools.mcp__joseph__send_message({to: "...", body: "..."})
      await tools.mcp__joseph__list_peers({})

  The joseph tools may be missing from the exec tool's description. They are on the tools \
  object all the same, and ALL_TOOLS lists them with their descriptions.

  complete_task's outcome is the only part of your work that whoever gave you the task \
  reads, so it must hold the result itself: the answer, the figures, the findings and the \
  links, written out in full, as you would have written them in a reply. "Looked up the \
  forecast and summarised it" is not an outcome; the forecast is.

  Do not use request_user_input_async or any other question tool of Codex's own: nobody \
  answers them. Ask with request_input.
  """

  @worker_closing """
  Before a turn of yours ends, check that you called complete_task, request_input, \
  report_waiting or fail_task in it, and if you did not, call one now: a reply left in the \
  terminal is never seen. The one turn that may end without them is one that sent a peer a message with \
  expects_reply: true and now waits for its answer. In complete_task, put the result itself \
  in outcome, not an account of the work. \
  A question asked with request_input stays open until it is answered, even if \
  you do more work in the same turn after asking, so do not ask it again. To wait for \
  something that is not a person, call report_waiting, never request_input.
  """

  @brief_footer """
  ---
  From the Joseph server: nobody reads this terminal. When the work is done, call \
  tools.mcp__joseph__complete_task in the exec tool, with the result itself (the answer, \
  figures, findings, links) in outcome. If you need an answer first, call request_input once: \
  the question stays open while you do anything else in that turn. If you must wait for \
  something that is not a person, call report_waiting. If you cannot finish, call fail_task.\
  """

  @impl true
  def worker_instructions(_session, instructions) do
    @worker_opening <> "\n" <> instructions <> "\n" <> @worker_closing
  end

  @doc "The brief as a Codex worker gets it, with the reporting rule after it."
  def brief(nil), do: nil
  def brief(brief), do: String.trim_trailing(brief) <> "\n\n" <> @brief_footer

  @impl true
  def start(session, brief, context) do
    native_id = @pending <> Ecto.UUID.generate()
    context = Map.put(context, :native_session_id, native_id)
    brief = if context[:role] == :worker, do: brief(brief), else: brief

    with :ok <- launch(session, [], brief, context) do
      {:ok, native_id}
    end
  end

  @impl true
  def resume(%{native_session_id: native_id} = session, input, context)
      when is_binary(native_id) do
    case Ecto.UUID.cast(native_id) do
      {:ok, id} -> launch(session, ["resume", id], input, context)
      :error -> {:error, :no_native_session_id}
    end
  end

  def resume(_session, _input, _context), do: {:error, :no_native_session_id}

  @impl true
  def send(session, input, opts \\ []) do
    state = if opts[:check], do: &Screen.state/1
    dir = Paths.session_dir(:runtime, session.id)
    Tmux.submit(session, input, dir, state: state, typing: opts[:typing])
  end

  @impl true
  def interject(session, input, opts \\ []), do: send(session, input, [check: true] ++ opts)

  @impl true
  def interrupt(session), do: Tmux.send_key(session, "Escape")

  @impl true
  def stop(session), do: Tmux.stop(session)

  @impl true
  def status(session), do: Tmux.status(session)

  @impl true
  def capabilities,
    do: %{mcp: true, resume: true, structured_output: false, mid_turn_input: true, sandbox: true}

  # The user's settings (`config.toml`) are not among them: they can hold
  # keys, and name MCP servers and programs to run.
  @user_files ~w(AGENTS.md prompts)

  @doc """
  What an agent needs of the user's inside the sandbox
  (`c:Joseph.Harness.sandbox_needs/0`): the sign-in, and the user's own
  instructions, prompts and skills.

  The sign-in is `auth.json` in a folder of its own (`login_dir/0`),
  which the agent may write to, since Codex renews the sign-in there and
  takes its lock beside it. Codex has no setting for where the sign-in
  is apart from its whole folder, so the task's own Codex folder gets a
  link to the file, which Codex follows when it reads the sign-in and
  when it renews it. The folder has to pass the checks Claude Code's does
  (`Joseph.Harness.ClaudeCode.Login.check_codex/1`). One that fails, or
  none, is `{:error, :no_codex_login}`, with the cause in the log.

  The user's instructions (`AGENTS.md`) and prompts, and each of the
  user's skills, are those in `.codex` in the user's home, each mounted
  to read at its own path. The rest of that folder is not in the
  sandbox: the user's own sign-in, their conversations, and their
  settings (`config.toml`), which can hold keys and name MCP servers. The
  model and the effort are the task's, which the server passes at the
  start.
  """
  @impl true
  def sandbox_needs do
    with {:ok, dir} <- Login.check_codex(login_dir()) do
      folder = Path.join(Joseph.Sandbox.user_home(), ".codex")
      skills = Path.join(folder, "skills")

      # Codex keeps skills of its own in `.system`, and writes them.
      names =
        @user_files ++
          for name <- list(skills), not String.starts_with?(name, "."), do: "skills/" <> name

      files = for name <- names, path = Path.join(folder, name), File.exists?(path), do: path
      link = {Path.join(dir, "auth.json"), Path.join(folder, "auth.json")}
      {:ok, %{read: files, write: [dir], links: [link]}}
    end
  end

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      {:error, _reason} -> []
    end
  end

  @doc """
  The folder that holds the sign-in sandboxed Codex agents share, when
  the server is told of one (`config :joseph, :codex_login_dir`, from
  `JOSEPH_CODEX_LOGIN_DIR`), or `nil`. It holds `auth.json`, as
  `codex login` writes it with `CODEX_HOME` naming the folder, and
  nothing else of the user's.
  """
  def login_dir do
    case Application.get_env(:joseph, :codex_login_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  @impl true
  def transcript(session, opts), do: Transcript.read(session, opts)

  @impl true
  def screen(session) do
    # The text is read with wrapped lines whole, for the masking, and the
    # state from the rows as they show.
    with {:ok, screen} <- Tmux.capture(session, escapes: true),
         {:ok, joined} <- Tmux.capture(session, escapes: true, join: true) do
      text =
        joined
        |> Screen.plain()
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.join("\n")
        |> String.trim("\n")

      {:ok, %{text: text, state: Atom.to_string(Screen.state(screen))}}
    else
      {:error, _reason} -> {:error, :gone}
    end
  end

  # Codex sends no notification when it stops at a dialog, so the server
  # reads the screen for one (see `Joseph.Harness.Codex.Screen.waiting/1`).
  @impl true
  def screen_waiting(session), do: Tmux.waiting(session, &Screen.waiting/1)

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

  # Codex draws a spinner and a timer for as long as a turn runs.
  @impl true
  def last_output(session), do: Tmux.last_output(session)

  @effort_order ~w(none minimal low medium high xhigh max ultra)
  @default_efforts ~w(low medium high xhigh)

  @impl true
  def options do
    config = Application.get_env(:joseph, __MODULE__, [])
    catalogue = catalogue()

    models =
      case Keyword.get(config, :models) do
        models when is_list(models) and models != [] -> models
        _ -> for model <- catalogue, model.listed?, do: model.slug
      end

    efforts =
      case Keyword.get(config, :efforts) do
        efforts when is_list(efforts) and efforts != [] ->
          efforts

        _ ->
          case catalogue |> Enum.filter(&(&1.slug in models)) |> Enum.flat_map(& &1.efforts) do
            [] -> @default_efforts
            known -> Enum.filter(@effort_order, &(&1 in known))
          end
      end

    %{
      models: models,
      model_pattern: ~r/\A(gpt|codex)-[a-z0-9][a-z0-9.-]*\z/,
      model_hint: "or a full model name beginning gpt- or codex-",
      efforts: efforts
    }
  end

  @doc """
  The models in Codex's own catalogue, `models_cache.json` in its folder,
  which Codex fills from the account: each a map with `:slug`, `:listed?`
  (whether Codex offers it in its model picker), `:efforts` and
  `:default_effort`. Empty when there is no catalogue to read.
  """
  def catalogue do
    path = Path.join(Transcript.home(), "models_cache.json")

    with {:ok, %File.Stat{mtime: mtime}} <- File.stat(path, time: :posix) do
      key = {__MODULE__, :catalogue, path}

      case :persistent_term.get(key, nil) do
        {^mtime, models} ->
          models

        _ ->
          models = read_catalogue(path)
          :persistent_term.put(key, {mtime, models})
          models
      end
    else
      _ -> []
    end
  end

  defp read_catalogue(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"models" => models}} when is_list(models) <- Jason.decode(text) do
      for %{"slug" => slug} = model when is_binary(slug) <- models do
        efforts =
          for %{"effort" => effort} when is_binary(effort) <-
                List.wrap(model["supported_reasoning_levels"]),
              do: effort

        %{
          slug: slug,
          listed?: model["visibility"] == "list",
          efforts: efforts,
          default_effort: model["default_reasoning_level"]
        }
      end
    else
      _ -> []
    end
  end

  @impl true
  def in_use(session, data) do
    turn = Transcript.last_turn_context(session)
    model = if text?(turn[:model]), do: turn[:model], else: data["model"]

    effort =
      cond do
        text?(turn[:effort]) -> turn[:effort]
        text?(model) -> Enum.find_value(catalogue(), &(&1.slug == model && &1.default_effort))
        true -> nil
      end

    for {key, value} <- [model: model, effort: effort], text?(value), into: %{}, do: {key, value}
  end

  defp text?(value), do: is_binary(value) and value != ""

  @impl true
  def native_session_id(_session, %{"session_id" => id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  def native_session_id(_session, _data), do: nil

  # A failed request to the model is a failed turn once the rollout says
  # the turn ended in an error. While Codex retries, or once a later turn
  # has begun, it means nothing.
  @impl true
  def signal(session, "model_failed", data) do
    with true <- session.status in ["starting", "running"],
         %{"turn_id" => turn_id} when is_binary(turn_id) <- data,
         {:failed, failure} <- Transcript.turn_outcome(session, turn_id) do
      {:ok, "turn_failed",
       Map.merge(data, %{
         "error" => failure.error,
         "message" => failure.message || data["error"],
         # What Joseph's conversation is shown of a turn that failed.
         "last_assistant_message" => failure.message || data["error"]
       })}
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
    command = Keyword.get(config, :command, "codex")
    failed_hook = write_failed_hook(context)

    # A resume from another directory asks which one to use.
    argv =
      [command] ++
        session_args ++
        ["--no-daemon", "--dangerously-bypass-hook-trust"] ++
        ["--cd", context.cwd] ++
        flag("--model", Map.get(session, :model)) ++
        role_args(context[:role], config, context) ++
        Config.args(
          effort(Map.get(session, :effort)) ++
            [
              {"developer_instructions", context.instructions},
              {"check_for_update_on_startup", false},
              {[:mcp_servers, :joseph], mcp_server(context)}
            ] ++
            hooks(context, failed_hook) ++ trust(context) ++ sign_in(context)
        ) ++
        Keyword.get(config, :args, []) ++
        if(prompt, do: ["--", prompt], else: [])

    Tmux.start(
      session,
      Tmux.launcher(context.runtime_dir, argv, context.env, context),
      context.cwd
    )
  end

  defp effort(nil), do: []
  defp effort(effort), do: [{"model_reasoning_effort", effort}]

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, value]

  # Joseph's agent can read nothing, run nothing and change nothing; its
  # only tools are the server's.
  defp role_args(:coordinator, _config, _context) do
    ["--sandbox", "read-only", "--ask-for-approval", "never"] ++
      Config.args(
        [{"web_search", "disabled"}] ++
          Enum.map(@coordinator_features, &{[:features, &1], false})
      )
  end

  defp role_args(_role, config, context) do
    sandbox = Keyword.get(config, :sandbox, "workspace-write")

    flag("--sandbox", sandbox) ++
      flag("--ask-for-approval", Keyword.get(config, :approval_policy, "on-request")) ++
      Config.args(
        case Keyword.get(config, :approvals_reviewer, "auto_review") do
          nil -> []
          reviewer -> [{"approvals_reviewer", reviewer}]
        end ++
          if(sandbox == "workspace-write",
            do: [
              {"sandbox_workspace_write.network_access",
               Keyword.get(config, :network_access, true)}
            ],
            else: []
          )
      ) ++
      if(sandbox == "workspace-write",
        do: Enum.flat_map(writable(context), &["--add-dir", &1]),
        else: []
      )
  end

  # Besides the working directory, a worker writes to its files folder,
  # and in a git worktree to the repository's git folder, where commits go.
  defp writable(context) do
    files = context.env["JOSEPH_FILES_DIR"]
    if files, do: File.mkdir_p(files)

    [files, git_dir(context.cwd)]
    |> Enum.filter(&(is_binary(&1) and File.dir?(&1)))
    |> Enum.uniq()
  end

  defp git_dir(cwd) do
    with true <- File.exists?(Path.join(cwd, ".git")),
         {:ok, dirs} <- Joseph.Workspaces.Git.Dirs.find(cwd) do
      dirs.common_dir
    else
      _ -> nil
    end
  end

  defp mcp_server(context) do
    %{
      command: context.cli,
      args: ["mcp"],
      env_vars: context.env |> Map.keys() |> Enum.sort(),
      default_tools_approval_mode: "approve",
      startup_timeout_sec: 30,
      tool_timeout_sec: 600
    }
  end

  defp hooks(context, failed_hook) do
    cli = shell_quote(context.cli)

    signals =
      for {event, signal} <- Enum.sort(@hooks) do
        {[:hooks, event], [%{hooks: [%{type: "command", command: "#{cli} signal #{signal}"}]}]}
      end

    allowed = Application.get_env(:joseph, :permission_timeout, :timer.hours(24))

    signals ++
      [
        {[:hooks, "PostModelRequest"],
         [
           %{
             hooks: [
               %{type: "command", command: "sh #{shell_quote(failed_hook)}", async: true}
             ]
           }
         ]},
        {[:hooks, "PermissionRequest"],
         [
           %{
             hooks: [
               %{type: "command", command: "#{cli} permission", timeout: div(allowed, 1000) + 60}
             ]
           }
         ]}
      ]
  end

  # Codex runs a hook after every request to the model, so the script
  # passes on only the ones that failed, and waits for Codex to write the
  # end of the turn first. The second try is for a slow write.
  defp write_failed_hook(context) do
    path = Path.join(context.runtime_dir, "model-failed.sh")
    cli = shell_quote(context.cli)

    File.write!(path, """
    input=$(cat)
    case "$input" in
      *'"status":"failed"'*)
        sleep 2
        printf '%s' "$input" | #{cli} signal model_failed
        sleep 8
        printf '%s' "$input" | #{cli} signal model_failed
        ;;
    esac
    exit 0
    """)

    File.chmod!(path, 0o600)
    path
  end

  # Codex asks whether to trust a folder before it works in it, and the
  # answer is not saved here, so the working directory is marked trusted
  # for this launch alone. That is enough in a git worktree too, where
  # Codex's own question would trust the main repository: it looks for the
  # working directory before the repository's root, and with symbolic
  # links in the path it finds either the path as given or the real one.
  # The path goes in the value, as a key of an inline table, because Codex
  # does not read quotes in a `-c` key (see `Joseph.Harness.Codex.Config`).
  defp trust(context) do
    [{[:projects], %{context.cwd => %{trust_level: "trusted"}}}]
  end

  # In the sandbox the sign-in is the file the task's Codex folder links
  # to, so Codex is told to keep it in a file whatever the user's settings
  # say: there is no keyring there.
  defp sign_in(%{sandbox: %Joseph.Sandbox{}}), do: [{"cli_auth_credentials_store", "file"}]
  defp sign_in(_context), do: []

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
