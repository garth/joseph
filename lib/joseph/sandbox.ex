defmodule Joseph.Sandbox do
  @moduledoc """
  The sandbox a task's agent can be made to run in: a view of the machine
  that holds the task's own folders and the system's programs, and
  nothing else of the user's. It is built with bubblewrap, as the same
  user, with no extra privilege.

  ## What a sandboxed task has

    * a home folder of its own (`home/1`), mounted where the server's
      user has theirs. The real one, with its keys, logins and settings,
      is not there;
    * its workspace, to write to. For a task branch's worktree it also
      has the repository's objects and branches, to write to, and the
      rest of the repository's git folder (its configuration and hooks
      among it) to read and not to change;
    * its files area, to write to, and the files attached to the messages
      it has been given, to read. They are in a folder of its own
      (`attach/2`) that is mounted where the server keeps every task's
      attachments, so a path the server names is the same inside, and a
      file on a later message can be given to an agent that is running;
    * the folder the server wrote its launch files in, to read, and the
      folder of the tasks' MCP socket (`Joseph.MCP.tasks_socket_path/0`),
      which is how it reports;
    * the system's programs and the few files of `/etc` that programs
      need (`Joseph.Sandbox.Mounts`), a `/tmp` of its own and its own
      processes alone;
    * an environment that holds only what is named: the session's own
      variables, the adapter's, and the names in `pass/0` as the tmux
      server has them.

  Other tasks' folders, other repositories, the server's database and
  folders, its sockets, the user's runtime folder (tmux, D-Bus, systemd)
  and the Nix daemon's socket are not mounted, so the task cannot reach
  them or the processes outside it. The network is the machine's own in
  this phase: the plan in `docs/sandbox-plan.md` says what each later
  phase adds.

  ## Who is sandboxed

  The policy decides (`Joseph.Policy.sandboxed?/3`), when a task first
  starts, and the session keeps the answer for its whole life
  (`sessions.sandbox`): an agent is resumed the way it was started,
  whatever the policy says by then. Joseph's own agent is never
  sandboxed. It has no tools but Joseph's.

  A task that must be sandboxed and cannot be is not started: `check/2`
  and `plan/2` give a reason and `explain/1` puts it in words for the
  user. It never runs without the sandbox instead.

  ## Configuration

  Under `config :joseph, Joseph.Sandbox`:

    * `:command` is the path of bubblewrap (`JOSEPH_TASK_SANDBOX`, which
      the NixOS module sets when `services.joseph.sandbox.enable` is on).
      Without it no task can be sandboxed, and one the policy sandboxes
      does not start.
    * `:claude_token_file` is the file that holds the token a sandboxed
      Claude Code signs in with (`Joseph.Harness.ClaudeCode`).
    * `:home_template` is a folder whose contents are copied into each
      new home, for the few settings a task should have, such as a
      `.gitconfig` with a name and an address for its commits.
    * `:read_only` are more folders every sandboxed task may read, for
      programs that are not in the Nix store.
    * `:pass` are more names of variables to pass on from the tmux
      server's environment.

  The homes are under `Joseph.Paths.get(:sandboxes)`.
  """

  alias Joseph.{Command, Harness, Paths, Policy, ServerEnv, Workspaces}
  alias Joseph.Sandbox.Mounts
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.Git.Dirs
  alias Joseph.Workspaces.Workspace

  @enforce_keys [:command, :home, :args]
  defstruct [:command, :home, :args, pass: [], env: %{}]

  @typedoc """
  What a launcher needs to start an agent in the sandbox: bubblewrap's
  path, the task's home, the options that mount its view (`:args`), the
  names of the variables to pass on from the tmux server (`:pass`) and
  the variables the sandbox sets itself (`:env`): `HOME`, and git's
  settings as the server's environment has them, with git's own
  housekeeping off, since the repository's shared folder cannot be
  written to.
  """
  @type t :: %__MODULE__{
          command: String.t(),
          home: String.t(),
          args: [String.t()],
          pass: [String.t()],
          env: %{String.t() => String.t()}
        }

  # What a program needs to find its way: where programs are, the
  # language and time zone, the terminal, the certificates to trust. None
  # of them is a secret, and none is the server's own.
  @pass ~w(PATH LANG LC_ALL LC_CTYPE LC_MESSAGES LC_COLLATE TZ TZDIR SHELL USER LOGNAME TERM
           COLORTERM TERMINFO TERMINFO_DIRS LOCALE_ARCHIVE SSL_CERT_FILE SSL_CERT_DIR
           NIX_SSL_CERT_FILE CURL_CA_BUNDLE NODE_EXTRA_CA_CERTS NIX_PATH NIX_PROFILES
           XDG_DATA_DIRS XDG_CONFIG_DIRS EDITOR PAGER CLAUDE_CODE_AUTO_COMPACT_WINDOW)

  @probe_timeout 5_000

  @doc "The path of bubblewrap, or `nil` when no sandbox is set up."
  def command do
    case config()[:command] do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  @doc """
  How `session` is to start: `{:ok, :on | :record | :off, rule}` with the
  setting that decided (`Joseph.Policy.sandboxed?/3`), or
  `{:error, :policy_unreadable}`.

  A session that has started in the sandbox stays in it. For any other
  the policy is read now. A policy that cannot be read says nothing about
  the task, so the task does not start, unless no sandbox is set up on
  this machine at all: then the task runs as it always has.
  """
  def decide(%Session{kind: "coordinator"}), do: {:ok, :off, "Joseph's own agent"}
  def decide(%Session{sandbox: true}), do: {:ok, :on, "the session started in the sandbox"}

  def decide(%Session{} = session) do
    workspace = Workspaces.get(session.workspace_id)

    case Policy.load() do
      {:ok, policy} ->
        {mode, rule} = Policy.sandboxed?(policy, type(workspace), repo(workspace))
        {:ok, mode, rule}

      {:error, _} ->
        if command(), do: {:error, :policy_unreadable}, else: {:ok, :off, "no sandbox is set up"}
    end
  end

  defp type(%Workspace{type: type}), do: type
  defp type(_none), do: "none"

  defp repo(%Workspace{type: "repo", repo: repo}), do: repo
  defp repo(_other), do: nil

  @doc """
  Whether `session` can run in the sandbox with the harness `adapter`:
  `:ok`, or `{:error, reason}` for `explain/1`. Bubblewrap is tried each
  time, with nothing mounted that matters, so that a machine where it
  cannot make a sandbox says so here and not as an agent that never
  appears.
  """
  def check(%Session{} = session, adapter) do
    cond do
      command() == nil ->
        {:error, :not_set_up}

      not Harness.sandbox?(adapter) ->
        {:error, {:harness, session.harness}}

      match?(%Workspace{type: "repo", lane: "direct"}, Workspaces.get(session.workspace_id)) ->
        {:error, :direct_lane}

      true ->
        probe(command())
    end
  end

  defp probe(command) do
    args =
      Mounts.namespaces() ++
        ["--ro-bind", "/", "/", "--proc", "/proc", "--dev", "/dev", "--", "true"]

    case Command.run(command, args, timeout: @probe_timeout, stderr_to_stdout: true, cd: "/") do
      {_output, 0} -> :ok
      {_output, _status} -> {:error, :unusable}
      :timeout -> {:error, :unusable}
    end
  rescue
    # The program is not there, or cannot be run.
    ErlangError -> {:error, :unusable}
  end

  @doc """
  Whether `session` could start in the sandbox as things are, without
  making anything: `:ok`, or `{:error, reason}`. It is `check/2`, with
  the checks on the worktree and on the harness's own login that a start
  would make. This is what `record` in the policy writes down.
  """
  def would(%Session{} = session, adapter) do
    with :ok <- check(session, adapter),
         {:ok, _folders} <- git(Workspaces.get(session.workspace_id)) do
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :sandbox_ready, 0),
        do: adapter.sandbox_ready(),
        else: :ok
    end
  end

  @doc """
  The sandbox for `session`, launched with `context` (`Joseph.Harness`):
  `{:ok, sandbox}`, or `{:error, reason}` for `explain/1`. Makes the
  task's home and temporary folder if they are not there.

  The git folders of a worktree are taken from what the server knows:
  the worktree must be a linked one of the listed repository, by the
  files that join them (`Joseph.Workspaces.Git.Dirs`), and the folders
  mounted must be real folders. The task can write to those files, so
  one it has pointed elsewhere mounts nothing.
  """
  def plan(%Session{} = session, context) do
    workspace = Workspaces.get(session.workspace_id)

    with command when is_binary(command) <- command() || {:error, :not_set_up},
         socket when is_binary(socket) <- Joseph.MCP.tasks_socket_path() || {:error, :no_socket},
         {:ok, home, tmp} <- folders(session.id),
         {:ok, attachments} <- attach(session.id, Map.get(context, :attachments, [])),
         {:ok, git} <- git(workspace) do
      spec = %{
        home: {home, System.user_home!()},
        tmp: tmp,
        cwd: context.cwd,
        write: [context.cwd | git.write] ++ List.wrap(context.env["JOSEPH_FILES_DIR"]),
        read:
          git.read ++
            [context.runtime_dir, Path.dirname(socket)] ++
            read_only(),
        read_at: [{attachments, Joseph.Attachments.root()}]
      }

      git = ServerEnv.git_settings() ++ [{"maintenance.auto", "false"}, {"gc.auto", "0"}]
      env = Map.put(ServerEnv.git_variables(git), "HOME", System.user_home!())

      {:ok,
       %__MODULE__{command: command, home: home, args: Mounts.args(spec), pass: pass(), env: env}}
    end
  end

  @doc """
  Puts the files of `folders`, each the folder of one attachment
  (`Joseph.Attachments.folders_for/2`), in the sandbox of the session
  `session_id`: `{:ok, dir}`, the folder that is mounted, read-only,
  where the server keeps attachments, or `{:error, {:home, reason}}`.

  A file is linked there, or copied when it cannot be linked, under its
  attachment's own folder name, so the task sees its own attachments at
  the paths the server gives and nobody else's. It can be called while
  the agent runs.
  """
  def attach(session_id, folders) when is_binary(session_id) do
    dir = Path.join([Paths.get(:sandboxes), session_id, "attachments"])

    with {:ok, _dir} <- Paths.private_dir(Path.join(Paths.get(:sandboxes), session_id)),
         :ok <- folder(dir),
         :ok <- each(folders, &attach_folder(&1, Path.join(dir, Path.basename(&1)))) do
      {:ok, dir}
    else
      {:error, reason} ->
        log("the attachments of #{session_id} could not be put in its sandbox", reason)
        {:error, {:home, reason}}
    end
  end

  defp attach_folder(from, to) do
    with {:ok, names} <- File.ls(from),
         :ok <- folder(to) do
      each(names, &attach_file(Path.join(from, &1), Path.join(to, &1)))
    else
      # An attachment whose file has gone is not there for any agent.
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Only a plain file is given, and one that is there already is left.
  defp attach_file(from, to) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(from),
         {:error, :enoent} <- File.lstat(to),
         {:error, _reason} <- File.ln(from, to) do
      File.cp(from, to)
    else
      _ -> :ok
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc "The home folder of the sandbox of the session `session_id`."
  def home(session_id), do: Path.join([Paths.get(:sandboxes), session_id, "home"])

  @doc """
  Removes the sandbox's folders of the session `session_id`: its home,
  its temporary folder and its attachments. `:ok`, or `{:error, reason}`
  when something is left.
  """
  def remove(session_id) when is_binary(session_id) do
    case File.rm_rf(Path.join(Paths.get(:sandboxes), session_id)) do
      {:ok, _removed} -> :ok
      {:error, reason, _path} -> {:error, reason}
    end
  end

  @doc "The names of the variables a sandboxed agent takes from the tmux server's environment."
  def pass do
    more =
      for name <- List.wrap(config()[:pass]),
          name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/,
          not ServerEnv.own?(name),
          do: name

    Enum.uniq(@pass ++ more)
  end

  @doc """
  The reason a task could not be sandboxed, in words for the user. Each
  says that nothing was started, since that is what the user needs to
  know first.
  """
  def explain(reason),
    do: "This task has to run in the sandbox, and " <> why(reason) <> ". Nothing was started."

  @doc "The reason alone, as the end of a sentence."
  def reason(reason), do: why(reason)

  defp why(:not_set_up),
    do:
      "no sandbox is set up on this server (services.joseph.sandbox.enable, or " <>
        "JOSEPH_TASK_SANDBOX with the path of bubblewrap)"

  defp why(:unusable),
    do: "bubblewrap could not make one on this machine: the server's log may say why"

  defp why({:harness, harness}),
    do:
      "the harness #{harness} cannot run in it yet. Claude Code can. Start the task with " <>
        "that, or turn the sandbox off for this kind of task in AGENTS.md"

  defp why(:direct_lane),
    do:
      "a task on a repository's direct lane works in the listed checkout itself, which the " <>
        "sandbox cannot hold apart yet. Give the task a branch, or turn the sandbox off for " <>
        "this repository in AGENTS.md"

  defp why(:policy_unreadable),
    do: "AGENTS.md cannot be read as a policy just now, so the server cannot tell whether it must"

  defp why(:no_claude_token),
    do:
      "Claude Code has no login to use there: the file that holds its token " <>
        "(services.joseph.sandbox.claudeTokenFile, or JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE) is " <>
        "not set, is empty or cannot be read. `claude setup-token` makes the token"

  defp why(:no_socket),
    do: "the server's socket for tasks is off, so the task could not report"

  defp why({:home, _reason}),
    do: "the server could not make the task's own home folder: its log says why"

  defp why({:workspace, reason}) when is_binary(reason),
    do: "its worktree is not one the server can mount: " <> reason

  defp why(_other), do: "the server could not make one: its log says why"

  ## The task's folders

  # A session's folder is for the server's user alone, as are the homes
  # in it.
  defp folders(session_id) do
    with {:ok, dir} <- Paths.private_dir(Path.join(Paths.get(:sandboxes), session_id)),
         home = Path.join(dir, "home"),
         tmp = Path.join(dir, "tmp"),
         :ok <- new_home(home),
         :ok <- folder(tmp) do
      {:ok, home, tmp}
    else
      {:error, reason} ->
        log("the sandbox's folders for #{session_id} could not be made", reason)
        {:error, {:home, reason}}
    end
  end

  # The template is copied into a home once, when the home is made. What
  # the task does with its home afterwards is its own.
  defp new_home(home) do
    case File.lstat(home) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        with :ok <- folder(home), do: template(home)

      {:ok, _other} ->
        {:error, "#{home} is not a folder"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp template(home) do
    case config()[:home_template] do
      template when is_binary(template) and template != "" ->
        case File.cp_r(template, home) do
          {:ok, _copied} -> :ok
          {:error, reason, _path} -> {:error, reason}
        end

      _ ->
        :ok
    end
  end

  defp folder(path) do
    with :ok <- File.mkdir_p(path), do: File.chmod(path, 0o700)
  end

  ## The git folders of a task branch's worktree

  defp git(%Workspace{type: "repo", lane: "direct"}), do: {:error, :direct_lane}

  defp git(%Workspace{type: "repo", repo: repo, path: path}) do
    with {:listed, listed} when is_binary(listed) <- {:listed, Workspaces.repo_path(repo)},
         {:ok, %Dirs{} = main} <- Dirs.find(listed),
         {:ok, %Dirs{} = dirs} <- Dirs.find(path),
         :ok <- of_repository(dirs, main),
         shared = for(name <- ~w(objects refs logs), do: Path.join(dirs.common_dir, name)),
         shared = Enum.filter(shared, &File.exists?/1),
         :ok <- real_folders([dirs.common_dir, dirs.git_dir | shared]) do
      {:ok, %{read: [dirs.common_dir], write: [dirs.git_dir | shared]}}
    else
      {:listed, _} -> {:error, {:workspace, "the repository #{repo} is not listed any more"}}
      {:error, :none} -> {:error, {:workspace, "it is not a git checkout"}}
      {:error, reason} when is_binary(reason) -> {:error, {:workspace, mount_refusal(reason)}}
    end
  end

  defp git(_workspace), do: {:ok, %{read: [], write: []}}

  # A worktree of the listed repository itself, whose own git folder is
  # directly under that repository's `worktrees`.
  defp of_repository(%Dirs{} = dirs, %Dirs{} = main) do
    cond do
      not Dirs.linked?(dirs) ->
        {:error, "it is not a worktree of a task branch"}

      dirs.common_dir != main.common_dir ->
        {:error, "it belongs to another repository than the one the task was given"}

      Path.dirname(dirs.git_dir) != Path.join(main.common_dir, "worktrees") ->
        {:error, "its git folder is not where the repository keeps its worktrees"}

      true ->
        :ok
    end
  end

  defp real_folders(paths) do
    Enum.find_value(paths, :ok, fn path ->
      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory}} -> nil
        _ -> {:error, "a git folder that should be a folder is not one"}
      end
    end)
  end

  # What `Dirs.find/1` says names paths, which a task chose. The user is
  # told that the files do not agree, and the log has the rest.
  defp mount_refusal(reason) do
    log("a worktree was not mounted in the sandbox", reason)
    "the files that join it to its repository do not agree"
  end

  defp read_only do
    for path <- List.wrap(config()[:read_only]), is_binary(path), File.exists?(path), do: path
  end

  defp log(what, reason) when is_binary(reason) do
    require Logger
    Logger.error("Sandbox: #{what}: #{reason}")
  end

  defp log(what, reason) do
    require Logger
    Logger.error("Sandbox: #{what}: #{Joseph.Failure.name(reason)}")
  end

  defp config, do: Application.get_env(:joseph, __MODULE__, [])
end
