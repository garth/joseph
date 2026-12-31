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
  (`answer_prompt/3`). It fails closed: a key is typed only when the
  screen, read whole, and Copilot's session log agree that the dialog is
  this request's and Copilot waits on nothing else. Enter is typed only
  for a path prompt that names exactly the notification's path on one
  line, while its first answer, "Yes" (once), is the one marked; Escape
  ("No") also for a shell command or another permission. Anything else is
  left for a person at the terminal. A prompt with no notification, such
  as "Session in use", is found on the screen (`screen_waiting/1`) and
  reported as blocked.

  ## In the sandbox

  An agent in the sandbox (`Joseph.Sandbox`) has a home of its own, so
  its Copilot folder is `.copilot` there, whatever `:home` says, and
  holds only its own conversations. The user's `config.json`, which
  holds their signed-in accounts, is not in it, and neither is anything
  of the GitHub CLI's. The agent signs in with a token the server reads
  from a file at each start (`:copilot_token_file` under `config :joseph,
  Joseph.Sandbox`) and gives it as `COPILOT_GITHUB_TOKEN`: a token made
  for Copilot's requests alone, never the user's GitHub login. Only a
  fine-grained personal access token is taken (`github_pat_`), which can
  be made with the "Copilot Requests" permission and nothing else: the
  tokens `gh` and a classic personal access token give open the user's
  repositories as well, and are refused (`:copilot_token_kind`). With no
  such token nothing is started. The user's instructions, agents, skills
  and hooks are there to read (`sandbox_needs/0`); their settings are
  not.

  Nothing is written for the folder's trust, since the file Copilot
  keeps it in would be one the task can write to. With `"allow-tools"`
  or `"allow-all"` the agent is given `COPILOT_ALLOW_ALL=true`, which
  has Copilot trust its working directory without asking, and
  `"allow-tools"` passes `--allow-all-paths` in place of the folders,
  because the sandbox is what limits the files there. With `"ask"`
  Copilot asks about the folder at the terminal the first time, and
  remembers the answer in the task's own home. The git hooks against a
  force push are left out: a sandboxed task has nothing to push with,
  and the server pushes for it.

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
  joseph-fail_task, joseph-report_waiting and joseph-report_progress, and every turn of \
  yours must call one of the first four. The tools for linked tasks are joseph-send_message and \
  joseph-list_peers.
  """

  @worker_closing """
  Before a turn of yours ends, check that you called joseph-complete_task, \
  joseph-request_input, joseph-report_waiting or joseph-fail_task in it, and if you did \
  not, call one now: a reply left in the terminal is never seen. The one turn that may end \
  without them is one that sent \
  a peer a message with expects_reply set to true and now waits for its answer. In \
  complete_task, put the result itself in outcome, not an account of the work. \
  A question asked with joseph-request_input stays open until it is answered, even if \
  you do more work in the same turn after asking, so do not ask it again. To wait for \
  something that is not a person, call joseph-report_waiting, never joseph-request_input.
  """

  @brief_footer """
  ---
  From the Joseph server: nobody reads this terminal. When the work is done, call \
  joseph-complete_task with the result itself (the answer, figures, findings, links) in \
  outcome. If you need an answer first, call joseph-request_input once: the question stays \
  open while you do anything else in that turn. If you must wait for something that is not a \
  person, call joseph-report_waiting. If you cannot finish, call joseph-fail_task.\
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
    context = Map.put(context, :native_session_id, native_id)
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
  def send(session, input, opts \\ []) do
    state = if opts[:check], do: &Screen.state/1
    dir = Paths.session_dir(:runtime, session.id)
    Tmux.submit(session, input, dir, state: state, typing: opts[:typing])
  end

  # Copilot queues a message typed while it works and gives it to the
  # agent. It is typed only when the prompt is on the screen and empty;
  # in a dialog the Enter that sends it would answer the dialog.
  @impl true
  def interject(session, input, opts \\ []), do: send(session, input, [check: true] ++ opts)

  @impl true
  def interrupt(session), do: Tmux.send_key(session, "Escape")

  @impl true
  def stop(session) do
    # The MCP file holds the session's token, and is written again at resume.
    result = Tmux.stop(session, ["mcp.json"])
    release_trust(session)
    result
  end

  @impl true
  def status(session), do: Tmux.status(session)

  @impl true
  def capabilities,
    do: %{mcp: true, resume: true, structured_output: false, mid_turn_input: true, sandbox: true}

  # The user's settings (`settings.json`) are not among them: they can
  # hold keys and name MCP servers. Their hooks are, and run inside.
  @user_files ~w(copilot-instructions.md instructions agents skills hooks)

  @doc """
  What an agent needs of the user's inside the sandbox
  (`c:Joseph.Harness.sandbox_needs/0`): a token to sign in with, or the
  answer is `{:error, reason}`, and the user's own instructions, agents,
  skills and hooks in `~/.copilot`, each mounted to read at its own
  path. The user's settings, `config.json`, which holds their signed-in
  accounts, their MCP servers and their conversations are not among
  them. The model is the task's, which the server passes at the start.
  """
  @impl true
  def sandbox_needs do
    with {:ok, _token} <- sandbox_token() do
      folder = Path.join(Joseph.Sandbox.user_home(), ".copilot")

      {:ok,
       %{
         read:
           for(name <- @user_files, path = Path.join(folder, name), File.exists?(path), do: path)
       }}
    end
  end

  # The server cannot ask what a token may do without using it, so it
  # goes by the kind: only a fine-grained token can be one for Copilot's
  # requests alone.
  defp sandbox_token do
    case Joseph.Sandbox.token(:copilot_token_file) do
      {:ok, "github_pat_" <> _ = token} -> {:ok, token}
      {:ok, _other} -> {:error, :copilot_token_kind}
      :error -> {:error, :no_copilot_token}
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
  opens, so that an answer given later reaches only that prompt.

    * For a path, where it leads once every link in it is followed, as
      this machine resolves it then. That goes in the request's
      `tool_input` as `"target"` (left out when the path is no link),
      which the web app shows with the request.
    * Which of Copilot's permission requests it is, from the session's
      log (`Joseph.Harness.Copilot.Transcript.pending_permissions/1`):
      when the log shows Copilot waiting on exactly one, and for a path
      prompt only when that one asks about exactly the notification's
      path, its ID and kind go in the request as `"copilot_request"`. A
      shell command's text goes in `tool_input` as `"command"`, for the
      web app to show.

  The request is marked `"pinned"`.
  """
  @impl true
  def pin_prompt(session, %{} = request) do
    subject = subject(request)

    target =
      with "/" <> _ <- subject,
           target when is_binary(target) and target != subject <- real_path(subject) do
        target
      else
        _ -> nil
      end

    pending = if is_map(session), do: Transcript.pending_permissions(session), else: :none
    copilot = pinned_request(pending, request)

    input = request |> input() |> Map.drop(["target", "command"])
    input = if target, do: Map.put(input, "target", target), else: input

    input =
      case copilot do
        %{"kind" => "commands", "command" => command} -> Map.put(input, "command", command)
        _ -> input
      end

    request
    |> Map.delete("copilot_request")
    |> Map.put("tool_input", input)
    |> Map.put("pinned", true)
    |> then(&if(copilot, do: Map.put(&1, "copilot_request", copilot), else: &1))
  end

  # The one request Copilot's log shows it waiting on, when it can be
  # this notification's.
  defp pinned_request({:ok, [%{"id" => id, "prompt" => prompt}]}, request) do
    kind = prompt["kind"]

    fits? =
      if path_request?(request),
        do: kind == "path" and prompt["paths"] == [subject(request)],
        else: kind != "path"

    if fits? do
      command = prompt["fullCommandText"]
      pin = %{"id" => id, "kind" => kind}
      if is_binary(command), do: Map.put(pin, "command", command), else: pin
    end
  end

  defp pinned_request(_pending, _request), do: nil

  # How long apart the two looks at the screen are.
  @steady_ms 150

  @doc """
  Answers a permission prompt on the screen, once a person has decided the
  request `request` (what `joseph permission copilot` sent, as
  `pin_prompt/2` pinned it) with `decision`. See `screen_answer/4` for
  when a key is typed and which.

  The screen is captured and checked twice, a moment apart, and the key
  is typed only when both give the same answer for the same dialog, so a
  screen caught in the middle of being drawn again types nothing. The
  second check and the key are still two tmux commands: a person typing
  in the same terminal in that moment could change what the key lands on.
  """
  @impl true
  def answer_prompt(session, request, %{} = decision) do
    allow = (decision["behavior"] || decision[:behavior]) == "allow"

    with {:ok, first} <- Tmux.capture(session, escapes: true),
         {:ok, key} <- screen_answer(first, request, allow, facts(session)),
         :ok <- Process.sleep(@steady_ms),
         {:ok, second} <- Tmux.capture(session, escapes: true),
         {:ok, ^key} <- screen_answer(second, request, allow, facts(session)),
         true <- Screen.dialog(first).rows == Screen.dialog(second).rows do
      Tmux.send_key(session, key)
    else
      {:error, reason} -> {:error, reason}
      _changed -> {:error, :other_dialog}
    end
  end

  # What an answer is checked against besides the screen: the permission
  # requests the log shows Copilot waiting on, and where a path leads now.
  defp facts(session) do
    %{pending: Transcript.pending_permissions(session), resolve: &real_path/1}
  end

  @doc """
  The key that answers the request `request` on `screen`, the approval if
  `allow` and the refusal if not: `{:ok, "Enter"}`, `{:ok, "Escape"}`, or
  why no key may be typed. Nothing is typed unless everything below holds;
  whatever cannot be checked is left for a person at the terminal.

  `facts` has `:pending`, the permission requests the session's log shows
  Copilot waiting on (`Joseph.Harness.Copilot.Transcript.pending_permissions/1`),
  and `:resolve`, a function that gives where a path leads now.

  For either key, the dialog must be a permission dialog at the bottom of
  the screen, drawn whole in a layout Copilot uses
  (`Joseph.Harness.Copilot.Screen.permission/1`), and the log must show
  Copilot waiting on exactly one permission request, this one: the one
  pinned when the request opened (`pin_prompt/2`) or, for a path request
  not pinned to one, one that asks about exactly its path.

  An approval (Enter) is only ever given to a path prompt, when:

    * the request was pinned, and its path is absolute and holds no
      spaces, controls, invisible characters or box lines
    * the log's request asks about exactly that one path, with the
      access the dialog names
    * the dialog asks about one path, in a box of one line that is
      exactly the path, or the path, `->` and the target pinned when the
      request opened, with the note about links exactly when there is a
      target; a path that wraps onto a second line is not approved
    * the path still leads where it did when the request opened
    * the marked answer is the first, "Yes", which allows the request
      once, never one that remembers it

  A refusal (Escape, the dialog's "No") grants nothing, so the dialog
  need only agree loosely with the log's request: a path dialog whose box
  begins with its path, a command whose box holds its command, or any
  other permission dialog for a request of another kind.

  The errors: `:no_prompt` when Copilot's own prompt is on the screen, so
  the dialog has gone; `:other_dialog` when the dialog on the screen
  cannot be read whole, or is not this request's; `:unverifiable` when it
  cannot be told for certain that the dialog is this request's, or the
  approval is of something that cannot be checked exactly on the screen;
  `:target_changed` when a path now leads somewhere else; and `:not_once`
  when the marked answer is not the one-time "Yes".
  """
  def screen_answer(screen, %{} = request, allow, %{} = facts) do
    if Screen.state(screen) in [:prompt, :draft] do
      {:error, :no_prompt}
    else
      case Screen.permission(screen) do
        nil -> {:error, :other_dialog}
        prompt when allow -> approve(prompt, request, facts)
        prompt -> refuse(prompt, request, facts)
      end
    end
  end

  defp approve(prompt, request, facts) do
    with {:ok, subject, target} <- approvable(request),
         {:path, shown} <- prompt,
         {:ok, asked} <- ours(request, facts.pending),
         :ok <- check(path_prompt?(asked, subject), :other_dialog),
         line = if(target, do: subject <> " -> " <> target, else: subject),
         :ok <-
           check(
             shown.access == access_words(asked["accessKind"]) and not shown.several and
               shown.paths == [line] and shown.note == (target != nil),
             :other_dialog
           ),
         :ok <- check(facts.resolve.(subject) == (target || subject), :target_changed),
         :ok <- check(shown.chosen == {1, "Yes"}, :not_once) do
      {:ok, "Enter"}
    else
      {kind, _shown} when kind in [:command, :other] -> {:error, :other_dialog}
      {:error, reason} -> {:error, reason}
    end
  end

  defp refuse({kind, shown}, request, facts) do
    with {:ok, asked} <- ours(request, facts.pending),
         :ok <- check(agrees?(kind, shown, asked), :other_dialog) do
      {:ok, "Escape"}
    end
  end

  # The path and target an approval of `request` needs, or
  # `{:error, :unverifiable}` when they cannot be checked exactly on the
  # screen: a request not pinned when it opened, one that is not for a
  # path, or a path or target that is not absolute, or holds characters a
  # box does not show as they are.
  defp approvable(request) do
    subject = subject(request)
    target = input(request)["target"]

    if request["pinned"] == true and path_request?(request) and plain_path?(subject) and
         (is_nil(target) or plain_path?(target)),
       do: {:ok, subject, target},
       else: {:error, :unverifiable}
  end

  # The one request the log shows Copilot waiting on, when it is this
  # request's: the one pinned when it opened, or, for a path request not
  # pinned to one, one that asks about exactly its path. With none, the
  # prompt has been answered; with more than one, or no log, or for a
  # request of another kind that was not pinned, which dialog is on the
  # screen cannot be told for certain.
  defp ours(request, {:ok, [%{"id" => id, "prompt" => asked}]}) do
    case request["copilot_request"] do
      %{"id" => ^id} -> {:ok, asked}
      %{"id" => _other} -> {:error, :other_dialog}
      _ -> unpinned(request, asked)
    end
  end

  defp ours(_request, {:ok, []}), do: {:error, :other_dialog}
  defp ours(_request, _pending), do: {:error, :unverifiable}

  defp unpinned(request, asked) do
    cond do
      path_prompt?(asked, subject(request)) -> {:ok, asked}
      path_request?(request) -> {:error, :other_dialog}
      true -> {:error, :unverifiable}
    end
  end

  defp path_prompt?(asked, subject), do: asked["kind"] == "path" and asked["paths"] == [subject]

  # Whether the dialog on the screen is, read loosely, the one the log
  # describes.
  defp agrees?(:path, shown, %{"kind" => "path", "paths" => [first | _]}) when is_binary(first),
    do: String.starts_with?(squash(Enum.join(shown.paths)), squash(first))

  defp agrees?(:command, shown, %{"kind" => "commands", "fullCommandText" => command})
       when is_binary(command),
       do: squash(Enum.join(shown.command)) == squash(command)

  defp agrees?(:other, _shown, %{"kind" => kind}) when kind not in ["path", "commands"],
    do: true

  defp agrees?(_kind, _shown, _asked), do: false

  # The words the path dialog uses for what a request may do.
  defp access_words("read"), do: "read"
  defp access_words("write"), do: "write"
  defp access_words(_other), do: "read or write"

  defp check(true, _reason), do: :ok
  defp check(_false, reason), do: {:error, reason}

  # Whether the request is for a path prompt: its notification says "Path
  # permission needed: ".
  defp path_request?(request) do
    message = input(request)["message"]
    is_binary(message) and String.starts_with?(message, "Path permission needed: ")
  end

  # An absolute path a box shows as it is: no spaces, controls, invisible
  # characters or box lines.
  defp plain_path?(text),
    do: is_binary(text) and text =~ ~r/\A\/[^\p{C}\p{Z}\s\x{2500}-\x{259F}]*\z/u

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
         {out, 0} <-
           System.cmd(exe, ["-m", "--", path],
             stderr_to_stdout: true,
             env: Joseph.ServerEnv.child()
           ) do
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

    with {:ok, env} <- launch_env(context, instructions_dir, config),
         :ok <- trust(config, context, session) do
      Tmux.start(session, Tmux.launcher(context.runtime_dir, argv, env, context), context.cwd)
    end
  end

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, value]

  # Joseph's agent has the server's tools and nothing else.
  defp role_args(:coordinator, _config, _context) do
    ["--available-tools", "joseph", "--allow-all-tools", "--disable-builtin-mcps"]
  end

  defp role_args(_role, config, context) do
    # In the sandbox the files an agent reaches are the sandbox's to limit.
    dirs =
      if sandboxed?(context) and permissions(config) == "allow-tools",
        do: ["--allow-all-paths"],
        else: Enum.flat_map(readable(context), &["--add-dir", &1])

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
  # reaches its files folder, the folders of the files attached to the
  # messages it has been given and to the one this launch hands it
  # (`:attachments` in the launch context; never one still queued, which
  # may be cancelled, and never the whole uploads location, which holds
  # every task's files and those still being uploaded) and, in a linked
  # git worktree, the worktree's own git folder. The repository's shared
  # git folder (its objects, refs, config and hooks) is not added. A file
  # attached to a later message is outside these until the agent is
  # started again, so reading it brings up Copilot's path prompt, which is
  # passed on to the user like any other.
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
  # has one, and its git folder is the repository's whole shared one; and
  # a `.git` file copied from another worktree leads to that worktree's
  # folder. So the folder is added only when it is a folder of its own
  # below the shared one's `worktrees` and its `gitdir` file, git's link
  # back to the worktree it belongs to, names this directory's `.git`
  # (see git-worktree(1), "Details"), which Joseph.Workspaces.Git.Dirs
  # checks.
  defp git_dir(cwd) do
    alias Joseph.Workspaces.Git.Dirs

    with true <- File.regular?(Path.join(cwd, ".git")),
         {:ok, dirs} <- Dirs.find(cwd),
         true <- Dirs.linked?(dirs) do
      dirs.git_dir
    else
      _ -> nil
    end
  end

  # The instructions are read from the folder this names, ahead of any the
  # user has named there. A configured `:home` is passed on, so that
  # Copilot uses the folder whose state file and logs Joseph reads. A
  # worker kept from force pushes runs git with the hooks of
  # `git_hooks/1`.
  #
  # An agent in the sandbox has a home of its own, and its Copilot folder
  # is the one there. It signs in with the token from the file, and with
  # nothing there is no agent: it would sit at a login screen.
  defp launch_env(%{sandbox: %Joseph.Sandbox{}} = context, instructions_dir, config) do
    case sandbox_token() do
      {:ok, token} ->
        trusted =
          if permissions(config) == "ask", do: %{}, else: %{"COPILOT_ALLOW_ALL" => "true"}

        {:ok,
         context.env
         |> Map.put("COPILOT_CUSTOM_INSTRUCTIONS_DIRS", instructions_dir)
         |> Map.put("COPILOT_GITHUB_TOKEN", token)
         |> Map.merge(trusted)}

      {:error, reason} ->
        {:error, {:sandbox, reason}}
    end
  end

  defp launch_env(context, instructions_dir, config) do
    name = "COPILOT_CUSTOM_INSTRUCTIONS_DIRS"
    theirs = if Joseph.ServerEnv.own?(name), do: nil, else: System.get_env(name)

    dirs =
      if theirs in [nil, ""], do: instructions_dir, else: instructions_dir <> "," <> theirs

    env = Map.put(context.env, name, dirs)

    env =
      case Keyword.get(config, :home) do
        home when is_binary(home) and home != "" -> Map.put(env, "COPILOT_HOME", home)
        _ -> env
      end

    if context[:role] != :coordinator and block_force_push?(config),
      do: {:ok, Map.merge(env, git_hooks_env(write_git_hooks(context)))},
      else: {:ok, env}
  end

  defp sandboxed?(context), do: match?(%{sandbox: %Joseph.Sandbox{}}, context)

  ## Trust

  # The task's folder is trusted for this session until it stops (see
  # `Joseph.Harness.Copilot.Trust`), unless a person trusted it already.
  defp trust(config, context, session) do
    if Keyword.get(config, :trust, true) and not sandboxed?(context) do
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
          Logger.warning(
            "Copilot's trust could not be taken back (#{Joseph.Failure.name(reason)})"
          )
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

  A setting whose variable the operator has made the server's alone is not
  copied, and the ones after it move up a place
  (`Joseph.ServerEnv.git_settings/1`).
  """
  def git_hooks_env(dir, env \\ System.get_env()) do
    Joseph.ServerEnv.git_variables(
      Joseph.ServerEnv.git_settings(env) ++ [{"core.hooksPath", dir}]
    )
  end

  @doc """
  The git hook a worker kept from force pushes runs, under every hook's
  name.

  As `pre-push` it refuses, whatever command or alias asked for it, a
  push that would delete a ref on the remote, change a ref there that is
  not a branch (a tag, say: git itself only replaces a tag when forced),
  or not fast-forward a branch: a remote commit that is not an ancestor
  of what is pushed (or is not known here, which a push that is not
  forced would not get past the remote either) means a forced update.
  Ancestry is read from the commits as they are, without the repository's
  replace refs or grafts, which only change history here and not on the
  remote. A new ref of any kind may be pushed. Then, as every other hook does, it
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
        if ! GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null \\
            git merge-base --is-ancestor "$rsha" "$lsha" 2>/dev/null; then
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
