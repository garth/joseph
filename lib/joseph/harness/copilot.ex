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
  `--resume` takes later. The environment (the session's token among it)
  goes in the launcher script, `launch.sh`, which only the owner may
  read, and never on tmux's command line. The brief is on Copilot's own
  command line (`--interactive=`), as Claude Code's and Codex's are on
  theirs, so anyone on the machine who may list its processes can read
  it.

  Copilot asks whether to trust a folder before it works in it, and keeps
  the answer in `trustedFolders` in its `config.json`, where a folder
  below a trusted one is trusted too. Before each launch the task's own
  working directory, and nothing above it, is put there for the session,
  unless a person trusted it already, and `stop/1` lets go of it: it is
  taken out once no open session holds it. A ledger beside the file
  records which entries are Joseph's (see `Joseph.Harness.Copilot.Trust`).

  ## Permissions

  Copilot's `permissionRequest` hook runs for every tool call, before
  Copilot's own rules, and says nothing of whether the call would have
  been allowed without asking, so it cannot pass on only the questions
  that need a person. The adapter does not use it. Workers run with the
  permissions in `:permissions`:

    * `"allow-tools"` (the default): `--allow-all-tools` and
      `--allow-all-urls`. Tools run without asking, and file access is
      limited to the working directory, the system's temporary folder,
      the session's files folder, the folders of the files attached to
      messages sent to the task before the launch and, in a linked git
      worktree, the worktree's own git folder (`readable/1`). These limits
      are Copilot's checks of the paths a tool names, which GitHub calls
      heuristic: there is no sandbox of the operating system's, so a shell
      command can still reach whatever the server's user can
    * `"allow-all"`: `--allow-all`, which asks about nothing
    * `"ask"`: Copilot's own rules (its "manual approval"); only the
      joseph tools are allowed outright

  Workers are also refused a force push, in every mode, unless
  `:block_force_push` is `false`, in three ways:

    * `--deny-tool` rules for a force flag written straight after
      `git push` (Copilot's rules only match the start of a command)
    * a `preToolUse` hook that refuses a shell command with `git push`
      and `--force`, `-f`, `--force-with-lease`, `--force-if-includes`,
      a `+` refspec or `--no-verify` anywhere after it, or one that names
      `core.hooksPath` or git's `GIT_CONFIG_*` variables
    * git hooks of Joseph's (`git_hook_script/0`), which the worker's git
      uses through `GIT_CONFIG_*` in its environment and which refuse, at
      `pre-push`, any update that would not fast-forward a branch on the
      remote, change a tag or another ref there that is not a branch, or
      delete one, however the push was asked for

  None of them is a boundary: a worker that sets out to can clear its
  environment, pass `--no-verify` by a name the hook does not see, or
  change refs through another tool (`gh api`, say). What stops a force
  push for certain is a rule on the remote, such as a protected branch.

  Whatever does reach a prompt on the screen sends a `notification` of
  type `permission_prompt`, whose hook runs `joseph permission copilot`.
  That opens a permission request on the server and waits for a person's
  answer in the web app; the server then answers the prompt on the screen
  (`answer_prompt/3`), but only while the dialog asks about exactly what
  the notification named: Enter while its first answer, "Yes" (once), is
  the one marked, or Escape for "No". A prompt with no notification, such
  as "Session in use", is found on the screen (`screen_waiting/1`) and
  reported as blocked.

  Every agent is launched with `--no-ask-user`, which takes away
  Copilot's question form: nobody sits at the terminal to answer it.

  Joseph's own agent (the role `:coordinator`) is launched with
  `--available-tools joseph`, which leaves it the joseph MCP server's tools
  and nothing else, and `--disable-builtin-mcps`.

  ## Turns that fail

  A request to the model that fails runs the `errorOccurred` hook, with
  `errorContext` `model_call`, after each try, and when Copilot gives up
  it writes a `session.error` to its log and runs no `agentStop`. Copilot
  retries for half a minute or more first. So a failed request runs a
  small script that sends the signal `model_failed` a moment later and
  then again at times over ten minutes (`failed_checks/0`), with the time
  it ran. `signal/3` looks in the log and makes it `turn_failed` once the
  turn has ended in an error; while Copilot is still retrying it has the
  server pass the signal again at each check of the agent for as long as
  the turn lasts (`:again`). It drops a signal or an error from before
  the turn the server has the session in began, so a new input never
  inherits the last turn's failure.

  ## Models

  The models and efforts come from Copilot itself, through its headless
  server's `models.list` (see `Joseph.Harness.Copilot.Catalogue`). Copilot
  does not refuse a model it does not know (it goes on with its default),
  so a session may only name one in that list.

  Configuration, under `config :joseph, Joseph.Harness.Copilot`:

    * `:command` is the Copilot command (default `copilot`)
    * `:home` is Copilot's folder, when it is not `COPILOT_HOME` or
      `.copilot` in the home directory. It is passed to Copilot as
      `COPILOT_HOME`
    * `:models` and `:efforts` are the models and effort levels a session
      may ask for, in place of Copilot's own list
    * `:permissions` is how workers run (above)
    * `:block_force_push`, set to `false`, lets workers force push
    * `:trust`, set to `false`, leaves Copilot's trust prompt alone
    * `:args` are extra arguments added to every launch
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  require Logger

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

  # A command that would push past the git hooks of `git_hook_script/0`,
  # or change where git looks for its hooks. Matched with grep -Ei.
  @hooks_bypass ~S'(^|[^[:alnum:]_.-])git([[:space:]]+[^[:space:];&|"\]+)*[[:space:]]+push([[:space:]]+[^[:space:];&|"\]+)*[[:space:]]+--no-verify|core\.hookspath|git_config_(count|parameters|key_|value_)'

  @force_push_refusal "Force pushes are switched off for Joseph's workers. Push without " <>
                        "--force, -f, --force-with-lease, a + refspec or --no-verify, and " <>
                        "leave git's hooks settings alone; if the push is rejected, pull " <>
                        "and rebase or merge, then push again. If the command only " <>
                        "mentions such a push in text, write that text with a file tool " <>
                        "instead. If the work really needs a force push, ask with " <>
                        "joseph-request_input."

  @git_refusal "Joseph: force pushes are switched off for this worker, so this push was refused. If the work really needs one, ask with joseph-request_input"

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
  def stop(session) do
    # The MCP file holds the session's token, and is written again at resume.
    Tmux.stop(session, ["mcp.json"])
    release_trust(session)
  end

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
  Pins what a permission prompt on the screen is about, when the request
  opens: for a path, where it leads once every link in it is followed, as
  this machine resolves it then. That goes in the request's `tool_input`
  as `"target"` (left out when the path is no link), which the web app
  shows with the request, and the request is marked `"pinned"`. The answer
  is later typed only into a dialog that shows that same target, so a link
  changed while the request waits does not get the approval given for the
  old one.
  """
  @impl true
  def pin_prompt(_session, %{} = request) do
    input = input(request)
    subject = subject(request)

    target =
      with "/" <> _ <- subject,
           target when is_binary(target) and target != subject <- real_path(subject) do
        target
      else
        _ -> nil
      end

    input = Map.delete(input, "target")
    input = if target, do: Map.put(input, "target", target), else: input
    request |> Map.put("tool_input", input) |> Map.put("pinned", true)
  end

  @doc """
  Answers a permission prompt on the screen, once a person has decided the
  request `request` (what `joseph permission copilot` sent, as
  `pin_prompt/2` pinned it) with `decision`. See `screen_answer/3` for
  when a key is typed and which.

  The screen is read and the key typed straight after, with nothing in
  between but reading the capture, but they are two tmux commands: a
  person typing in the same terminal in that moment could still change
  what the key lands on.
  """
  @impl true
  def answer_prompt(session, request, %{} = decision) do
    allow = (decision["behavior"] || decision[:behavior]) == "allow"

    with {:ok, screen} <- Tmux.capture(session, escapes: true),
         {:ok, key} <- screen_answer(screen, request, allow) do
      Tmux.send_key(session, key)
    end
  end

  @doc """
  The key that answers the request `request` on `screen`, the approval if
  `allow` and the refusal if not: `{:ok, "Enter"}`, `{:ok, "Escape"}`, or
  why no key may be typed.

  The dialog must be the one at the bottom of the screen (see
  `Joseph.Harness.Copilot.Screen.dialog/1`); text elsewhere, such as an
  earlier dialog still showing above, counts for nothing. For an
  approval:

    * its title must be the one for the kind of request ("Allow path
      access" for "Path permission needed")
    * the one box inside it must show exactly what the request names
      (for a link, that, `->` and the target pinned when the request
      opened). A text Joseph cannot read back exactly from the screen (one
      with spaces, box lines or invisible characters in it) is never
      approved from here
    * the marked answer must be the first, "Yes", which allows the request
      once, never one that remembers it

  A refusal (Escape, the dialog's "No") needs only an approval dialog
  whose box shows the request's path, read loosely, since it can grant
  nothing.

  The errors: `:no_prompt` when Copilot's own prompt is on the screen, so
  the dialog has gone; `:other_dialog` when a dialog is on the screen
  that is not this request's, or cannot be read; `:unverifiable` for an
  approval of a request whose text cannot be checked on the screen; and
  `:not_once` when the marked answer is not the one-time "Yes".
  """
  def screen_answer(screen, %{} = request, allow) do
    if Screen.state(screen) in [:prompt, :draft] do
      {:error, :no_prompt}
    else
      case Screen.approval(screen) do
        %{subject: lines} = approval when is_list(lines) -> decide(approval, request, allow)
        _ -> {:error, :other_dialog}
      end
    end
  end

  defp decide(approval, request, allow) do
    case expected(request) do
      {:ok, title, text} ->
        cond do
          String.downcase(approval.title || "") != title -> {:error, :other_dialog}
          not Screen.shows?(approval.subject, text) -> {:error, :other_dialog}
          not allow -> {:ok, "Escape"}
          approval.chosen == {1, "Yes"} -> {:ok, "Enter"}
          true -> {:error, :not_once}
        end

      {:error, :unverifiable} when allow ->
        {:error, :unverifiable}

      # A refusal grants nothing, so the dialog need only be an approval
      # whose box names the request's path, read without spaces.
      {:error, :unverifiable} ->
        subject = request |> subject() |> String.trim()
        shown = squash(Enum.join(approval.subject))

        if String.starts_with?(approval.title || "", "Allow ") and subject != "" and
             (shown == squash(subject) or String.starts_with?(shown, squash(subject) <> "->")),
           do: {:ok, "Escape"},
           else: {:error, :other_dialog}
    end
  end

  # The dialog title and the text in its box that approving `request`
  # needs, or `{:error, :unverifiable}` when they cannot be known or read
  # back exactly: a request not pinned when it opened, one whose message
  # does not say what kind of permission it is, or a path or target with
  # characters that a box does not show as they are.
  defp expected(request) do
    message = input(request)["message"]
    target = input(request)["target"]
    subject = subject(request)

    with true <- request["pinned"] == true,
         true <- is_binary(message),
         [_, kind] <- Regex.run(~r/\A(\w+) permission needed: /, message),
         true <- plain?(subject),
         true <- is_nil(target) or (is_binary(target) and plain?(target)) do
      text = if target, do: subject <> " -> " <> target, else: subject
      {:ok, "allow #{String.downcase(kind)} access", text}
    else
      _ -> {:error, :unverifiable}
    end
  end

  # Text a box shows as it is: no spaces, controls, invisible characters
  # or box lines.
  defp plain?(text),
    do: is_binary(text) and text =~ ~r/\A[^\p{C}\p{Z}\s\x{2500}-\x{259F}]+\z/u

  # What a request's prompt is about: the part of the notification's
  # message after its first colon, such as a path, exactly as it is (a
  # space at its end may belong to the path).
  defp subject(request) do
    message = input(request)["message"]
    message = if is_binary(message), do: message, else: ""

    case String.split(message, ": ", parts: 2) do
      [_title, subject] -> subject
      [_message] -> ""
    end
  end

  defp input(%{"tool_input" => %{} = input}), do: input
  defp input(_request), do: %{}

  defp squash(text), do: String.replace(text, ~r/[\s│]/u, "")

  # Where `path` leads once every link in it is followed, as Copilot shows
  # it after an arrow, or nil.
  defp real_path(path) do
    with exe when is_binary(exe) <- System.find_executable("realpath"),
         {out, 0} <- System.cmd(exe, ["-m", "--", path], stderr_to_stdout: true) do
      String.trim_trailing(out, "\n")
    else
      _ -> nil
    end
  rescue
    _ -> nil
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
  # turn ended in an error. While Copilot retries it means nothing yet, so
  # the server is asked to look again (`:again`) for as long as the turn
  # lasts. The failure must belong to the turn the server has the session
  # in: the hook's script sends the time it ran (`joseph_at`), which must
  # be after the turn began (`turn_started_at`, which the server sets) and
  # after the turn before ended in the log, and the error itself must be
  # written after the turn began. A signal or an error without those times
  # is not taken: until Copilot writes the next turn's first line, the log
  # still ends with the last turn's error, which a new input must not
  # inherit.
  @impl true
  def signal(session, "model_failed", data) do
    data = if is_map(data), do: data, else: %{}
    at = data["joseph_at"]
    began = Map.get(session, :turn_started_at)

    with true <- session.status in ["starting", "running"],
         true <- is_integer(at) and not before?(at, began),
         outcome when outcome != :completed <- Transcript.turn_outcome(session) do
      case outcome do
        :pending ->
          :again

        {:failed, failure} ->
          if not before?(at, failure[:since]) and written_in_turn?(failure[:at], began) do
            hook = if is_map(data["hook"]), do: data["hook"], else: data
            message = failure.message || get_in(hook, ["error", "message"])

            {:ok, "turn_failed",
             %{
               "error" => failure.error,
               "message" => message,
               # What Joseph's conversation is shown of a turn that failed.
               "last_assistant_message" => message
             }}
          else
            :ignore
          end
      end
    else
      _ -> :ignore
    end
  end

  def signal(_session, event, data), do: {:ok, event, data}

  # Whether a hook that ran at `at` (seconds since the epoch, as `date +%s`
  # gives it) ran before `time`. A second is allowed for the clock's
  # rounding down.
  defp before?(_at, nil), do: false
  defp before?(at, %DateTime{} = time), do: at + 1 < DateTime.to_unix(time)

  # Whether the log wrote the error at `at` in the turn that began at
  # `began`. An error with no time is not taken.
  defp written_in_turn?(nil, _began), do: false
  defp written_in_turn?(%DateTime{}, nil), do: true

  defp written_in_turn?(%DateTime{} = at, %DateTime{} = began),
    do: DateTime.compare(at, began) != :lt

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

    env = launch_env(context, instructions_dir, config)

    with :ok <- trust(config, context, session) do
      Tmux.start(session, Tmux.launcher(context.runtime_dir, argv, env), context.cwd)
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
  # reaches its files folder, the folders of the files the user attached
  # to messages sent to this task (`:attachments` in the launch context;
  # never the whole uploads location, which holds every task's files and
  # those still being uploaded) and, in a linked git worktree, the
  # worktree's own git folder. The repository's shared git folder (its
  # objects, refs, config and hooks) is not added. A file attached to a
  # later message is outside these until the agent is started again, so
  # reading it brings up Copilot's path prompt, which is passed on to the
  # user like any other.
  defp readable(context) do
    files = context.env["JOSEPH_FILES_DIR"]
    if files, do: File.mkdir_p(files)

    ([files] ++ List.wrap(context[:attachments]) ++ [git_dir(context.cwd)])
    |> Enum.filter(&(is_binary(&1) and File.dir?(&1)))
    |> Enum.uniq()
  end

  # The git folder of a linked worktree (`<repository>/.git/worktrees/<name>`),
  # which holds its HEAD and index. A clone's is inside the working
  # directory already. A `.git` file is not enough to tell: a checkout
  # made with `--separate-git-dir`, or a `.git` file written by hand, also
  # has one, and its git folder is the repository's whole shared one. So
  # the folder is added only when it is a folder of its own below the
  # shared one's `worktrees`.
  defp git_dir(cwd) do
    args = ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"]

    with true <- File.regular?(Path.join(cwd, ".git")),
         {out, 0} <-
           Joseph.Command.run("git", args, cd: cwd, stderr_to_stdout: true, timeout: 10_000),
         [dir, common] <- String.split(out, "\n", trim: true),
         true <- Path.dirname(Path.expand(dir)) == Path.join(Path.expand(common), "worktrees") do
      dir
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The instructions are read from the folder this names, ahead of any the
  # user has named there. A configured `:home` is passed on, so that
  # Copilot uses the folder whose state file and logs Joseph reads. A
  # worker kept from force pushes runs git with the hooks of
  # `git_hooks/1`.
  defp launch_env(context, instructions_dir, config) do
    dirs =
      case System.get_env("COPILOT_CUSTOM_INSTRUCTIONS_DIRS") do
        value when value in [nil, ""] -> instructions_dir
        value -> instructions_dir <> "," <> value
      end

    env = Map.put(context.env, "COPILOT_CUSTOM_INSTRUCTIONS_DIRS", dirs)

    env =
      case Keyword.get(config, :home) do
        home when is_binary(home) and home != "" -> Map.put(env, "COPILOT_HOME", home)
        _ -> env
      end

    if context[:role] != :coordinator and block_force_push?(config),
      do: Map.merge(env, git_hooks_env(write_git_hooks(context))),
      else: env
  end

  ## Trust

  # The task's folder is trusted for this session until it stops (see
  # `Joseph.Harness.Copilot.Trust`), unless a person trusted it already.
  defp trust(config, context, session) do
    if Keyword.get(config, :trust, true) do
      Trust.acquire(Path.expand(context.cwd), session.id, trust_file(config),
        legacy: trust_roots(),
        alive?: &holds_trust?/1
      )
    else
      :ok
    end
  end

  # Lets go of the trust the launch gave the task's folder; the folder is
  # taken out once no other session holds it.
  defp release_trust(session) do
    config = Application.get_env(:joseph, __MODULE__, [])

    if Keyword.get(config, :trust, true) do
      case Trust.release(session.id, trust_file(config), alive?: &holds_trust?/1) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Copilot's trust could not be taken back (#{inspect(reason)})")
      end
    end

    :ok
  end

  # Whether a session may still need the folder it was trusted for: it is
  # open, or its agent still runs. A session the database does not know,
  # or that has closed and whose agent has gone, does not.
  defp holds_trust?(id) do
    open =
      try do
        case Joseph.Repo.get(Joseph.Sessions.Session, id) do
          %Joseph.Sessions.Session{} = session -> not Joseph.Sessions.Session.closed?(session)
          nil -> false
        end
      rescue
        _ -> false
      end

    open or Tmux.alive?(%Joseph.Sessions.Session{id: id})
  end

  defp trust_file(config), do: Keyword.get(config, :config_file, Trust.config_file())

  # The folders that hold every task, which earlier versions trusted as a
  # whole and kept no record of.
  defp trust_roots do
    for root <- [
          safe(fn -> Paths.get(:workspaces) end),
          safe(fn -> Paths.get(:scratch) end),
          safe(fn -> Joseph.Vault.dir(:workspaces) end)
        ],
        is_binary(root),
        do: Path.expand(root)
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

  ## Force pushes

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
  the pattern above, or one that would get round the git hooks of
  `git_hook_script/0`.

  It reads the command as text, so it is a first line of defence only: a
  command built at run time (an alias, a variable, `sh -c` of something
  decoded) passes it. The git hooks catch what git itself is asked to
  push, however the command was written.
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
        if printf '%s' "$input" | grep -Eq #{shell_quote(@force_push)} ||
           printf '%s' "$input" | grep -Eiq #{shell_quote(@hooks_bypass)}; then
          printf '%s\\n' #{shell_quote(refusal)}
        fi
        ;;
    esac
    exit 0
    """
  end

  # The hooks git looks for in a working tree, apart from those a server
  # runs when it is pushed to and `fsmonitor-watchman`, which is named in
  # the config and not looked for.
  @git_hooks ~w(applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit
                prepare-commit-msg commit-msg post-commit pre-rebase post-checkout post-merge
                pre-push reference-transaction pre-auto-gc post-rewrite sendemail-validate
                post-index-change p4-changelist p4-prepare-changelist p4-post-changelist
                p4-pre-submit)

  # A folder of git hooks, each the script of `git_hook_script/0`, which
  # the worker's git uses in place of the repository's own (`core.hooksPath`,
  # set in the environment by `git_hooks_env/1`, so that nothing in the
  # repository changes).
  defp write_git_hooks(context) do
    dir = Path.join(context.runtime_dir, "git-hooks")
    File.mkdir_p!(dir)
    script = git_hook_script()

    for name <- @git_hooks do
      path = Path.join(dir, name)
      File.write!(path, script)
      File.chmod!(path, 0o700)
    end

    dir
  end

  @doc """
  The environment that makes git use the hooks in `dir`: the variables
  `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`,
  which git (2.31 and later) reads as configuration given on its command
  line. The settings the server's own environment gives that way are
  kept, ahead of it, and all of them are written out: the agent's tmux
  server may have been started with another environment, which would
  otherwise supply (or lack) the earlier ones.
  """
  def git_hooks_env(dir, env \\ System.get_env()) do
    count =
      case Integer.parse(env["GIT_CONFIG_COUNT"] || "") do
        {n, ""} when n >= 0 -> n
        _ -> 0
      end

    # Git refuses a count with a slot missing, so only the slots up to the
    # first gap are kept.
    kept =
      0
      |> Stream.iterate(&(&1 + 1))
      |> Stream.take(count)
      |> Stream.map(&{&1, env["GIT_CONFIG_KEY_#{&1}"], env["GIT_CONFIG_VALUE_#{&1}"]})
      |> Enum.take_while(fn {_n, key, value} -> is_binary(key) and is_binary(value) end)

    n = length(kept)

    kept
    |> Enum.flat_map(fn {i, key, value} ->
      [{"GIT_CONFIG_KEY_#{i}", key}, {"GIT_CONFIG_VALUE_#{i}", value}]
    end)
    |> Map.new()
    |> Map.merge(%{
      "GIT_CONFIG_COUNT" => Integer.to_string(n + 1),
      "GIT_CONFIG_KEY_#{n}" => "core.hooksPath",
      "GIT_CONFIG_VALUE_#{n}" => dir
    })
  end

  @doc """
  The git hook a worker kept from force pushes runs, under every hook's
  name.

  As `pre-push` it refuses, whatever command or alias asked for it, a
  push that would delete a ref on the remote, change a ref there that is
  not a branch (a tag, say: git itself only replaces a tag when forced),
  or not fast-forward a branch: a remote commit that is not an ancestor
  of what is pushed (or is not known here, which a push that is not
  forced would not get past the remote either) means a forced update. A
  new ref of any kind may be pushed. Then, as every other hook does, it
  runs the repository's own hook of that name, if it has one, found as
  git would find it without the setting that points git here: that one
  setting among `GIT_CONFIG_*` is renamed for the one git command that
  looks, and any other, `core.hooksPath` among them, still counts.

  `git push --no-verify` skips it, and so does a command that sets
  `core.hooksPath` itself or clears the environment; the `preToolUse`
  script refuses those that are written out.
  """
  def git_hook_script do
    """
    #!/bin/sh
    # Written by the Joseph server: refuses forced pushes, then runs the
    # repository's own hook.
    name=$(basename "$0")
    folder=$(dirname "$0")
    here=$(cd "$folder" && pwd)

    # The setting among GIT_CONFIG_* that points git here.
    mine=
    i=0
    while [ "$i" -lt "${GIT_CONFIG_COUNT:-0}" ] 2>/dev/null; do
      eval "key=\\${GIT_CONFIG_KEY_$i-} value=\\${GIT_CONFIG_VALUE_$i-}"
      case "$key" in
        [cC][oO][rR][eE].[hH][oO][oO][kK][sS][pP][aA][tT][hH])
          if [ "$value" = "$folder" ] || [ "$value" = "$here" ]; then mine=$i; fi ;;
      esac
      i=$((i + 1))
    done

    if [ -n "$mine" ]; then
      own=$(env "GIT_CONFIG_KEY_$mine=joseph.hookspath" git rev-parse --git-path hooks 2>/dev/null)
    else
      own=$(git rev-parse --git-path hooks 2>/dev/null)
    fi
    case "$own" in "$here" | "$folder" | "") own= ;; esac

    if [ "$name" = pre-push ]; then
      input=$(cat)
      printf '%s\\n' "$input" | while read -r lref lsha rref rsha; do
        [ -n "$rref" ] || continue
        case "$lsha" in
          *[!0]*) ;;
          *) echo "#{@git_refusal} (it would delete $rref on the remote)" >&2; exit 1 ;;
        esac
        case "$rsha" in
          *[!0]*) ;;
          *) continue ;;
        esac
        case "$rref" in
          refs/heads/*) ;;
          *) echo "#{@git_refusal} (it would replace $rref on the remote)" >&2; exit 1 ;;
        esac
        if ! git merge-base --is-ancestor "$rsha" "$lsha" 2>/dev/null; then
          echo "#{@git_refusal} (it would not fast-forward $rref)" >&2
          exit 1
        fi
      done || exit 1

      if [ -n "$own" ] && [ -x "$own/$name" ]; then
        printf '%s\\n' "$input" | "$own/$name" "$@"
        exit $?
      fi
      exit 0
    fi

    if [ -n "$own" ] && [ -x "$own/$name" ]; then
      exec "$own/$name" "$@"
    fi
    exit 0
    """
  end

  ## Failed turns

  # Copilot runs `errorOccurred` after each failed try of a request, and
  # may go on retrying for half a minute or more before it gives up and
  # writes the end of the turn. So the script passes on only a failed
  # request to the model, in the background, again and again for ten
  # minutes, with the time it ran; `signal/3` makes it `turn_failed` once
  # the log shows the turn that request was in ended in an error.
  @failed_checks [2, 8, 20, 30, 60, 120, 360]

  @doc "The seconds after a failed request at which the server is asked to look again."
  def failed_checks, do: Enum.scan(@failed_checks, &+/2)

  defp write_failed_hook(context) do
    path = Path.join(context.runtime_dir, "model-failed.sh")
    File.write!(path, failed_hook_script(context.cli))
    File.chmod!(path, 0o600)
    path
  end

  @doc false
  def failed_hook_script(cli) do
    cli = shell_quote(cli)

    tries =
      Enum.map_join(@failed_checks, "\n", fn wait ->
        "      sleep #{wait}\n      printf '%s' \"$payload\" | #{cli} signal model_failed"
      end)

    """
    input=$(cat)
    case "$input" in
      *'"errorContext":"model_call"'*)
        payload=$(printf '{"joseph_at":%s,"hook":%s}' "$(date +%s)" "$input")
        (
    #{tries}
        ) >/dev/null 2>&1 &
        ;;
    esac
    exit 0
    """
  end

  # The files hold the session's token, so only the owner may read them.
  defp write_json(context, name, data) do
    path = Path.join(context.runtime_dir, name)
    Joseph.PrivateFile.write!(path, Jason.encode!(data, pretty: true))
    path
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
