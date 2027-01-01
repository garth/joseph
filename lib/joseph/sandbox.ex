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
    * its workspace, to write to. On a repository that is a repository
      of the task's own (`Joseph.Workspaces.Copy`), whole in its folder:
      the listed checkout, its git folder, its settings and the other
      tasks' worktrees are not there;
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
    * a few of the user's git settings, to read, in a file the server
      writes for it: the name and address for its commits and some plain
      choices of how git behaves, and none that can hold a credential or
      name a program. The user's own settings files are not there;
    * the folders the policy gives its workspace (`sandbox.folders`), to
      read, or to write to where the policy says so;
    * what its harness needs of the user's (`c:Joseph.Harness.sandbox_needs/0`):
      for Claude Code and for Codex the sign-in's folder, and the user's
      instructions, to read;
    * the Nix daemon's socket, unless Nix trusts the server's user
      (`nix_socket/0`);
    * an environment that holds only what is named: the session's own
      variables, the adapter's, and the names in `pass/0` as the tmux
      server has them.

  Other tasks' folders, other repositories, the server's database and
  folders, its sockets and the user's runtime folder (tmux, D-Bus,
  systemd) are not mounted, so the task cannot reach them or the
  processes outside it. It has no key or login to push with: the server
  pushes its branch for it (`Joseph.Workspaces.Push`). The network is the
  machine's own: the sandbox does not yet limit what a task connects to.

  ## The memory limit

  With `:memory_max` set, the agent and everything it starts run in a
  systemd scope of the user's own manager that may hold that much memory
  and no swap, and a fixed number of processes (`scope/0`). When the task
  outgrows it the kernel stops the largest process in the scope and the
  rest carry on, so a build that grew too large ends as "Killed" and the
  agent can say so. If the agent itself went, the task fails and its
  failure names the limit (`memory_report/1`). A machine where no such
  scope can be made starts no sandboxed task (`check/2`).

  Every scope is in one slice (`slice/0`), where a limit on all the
  sandboxed tasks together is set. At that total the kernel stops the
  largest process among all of them, which can be another task's.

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
      Claude Code signs in with when the sign-in has no folder of its own
      (`Joseph.Harness.ClaudeCode`).
    * `:copilot_token_file` is the file that holds the token a sandboxed
      Copilot signs in with (`Joseph.Harness.Copilot`).
    * `:opencode_auth_file` is the file that holds the sign-in a sandboxed
      OpenCode imports at each start (`Joseph.Harness.OpenCode`).
    * `:nix` is the `nix` program that is asked whether the daemon trusts
      the server's user, `"nix"` by default, or `false` to leave the
      socket out.
    * `:memory_max` is the most memory one sandbox may hold, as systemd
      writes it (`MemoryMax=`): a share of the machine's such as `25%`,
      or a size such as `8G` (`JOSEPH_SANDBOX_MEMORY_MAX`, which the NixOS
      module sets from `services.joseph.sandbox.memoryMax`). Without it
      there is no limit.
    * `:scope` is the `systemd-run` program that makes the scope
      (`JOSEPH_SANDBOX_SCOPE`), `"systemd-run"` by default.

  The homes are under `Joseph.Paths.get(:sandboxes)`.
  """

  alias Joseph.{Command, Harness, Paths, Policy, ServerEnv, Workspaces}
  alias Joseph.Sandbox.{Grants, Mounts}
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.Git.Dirs
  alias Joseph.Workspaces.Workspace

  @enforce_keys [:command, :home, :args]
  defstruct [:command, :home, :args, :stat, pass: [], env: %{}, pins: [], scope: []]

  @typedoc """
  What a launcher needs to start an agent in the sandbox: bubblewrap's
  path, the task's home, the options that mount its view (`:args`), the
  names of the variables to pass on from the tmux server (`:pass`) and
  the variables the sandbox sets itself (`:env`): `HOME`, and those of
  the settings the server's environment gives git that are on the list
  of plain ones. `:pins` are the folders the sandbox checks before it
  becomes the agent, each with the device and inode it had when it was
  judged, and `:stat` the program that reads them. `:scope` is the command that
  runs the sandbox under the memory limit (`scope/0`).
  """
  @type t :: %__MODULE__{
          command: String.t(),
          home: String.t(),
          args: [String.t()],
          pass: [String.t()],
          env: %{String.t() => String.t()},
          stat: String.t() | nil,
          pins: [{String.t(), String.t()}],
          scope: [String.t()]
        }

  # What a program needs to find its way: where programs are, the
  # language and time zone, the terminal, the certificates to trust. None
  # of them is a secret, and none is the server's own.
  @pass ~w(PATH LANG LC_ALL LC_CTYPE LC_MESSAGES LC_COLLATE TZ TZDIR SHELL USER LOGNAME TERM
           COLORTERM TERMINFO TERMINFO_DIRS LOCALE_ARCHIVE SSL_CERT_FILE SSL_CERT_DIR
           NIX_SSL_CERT_FILE CURL_CA_BUNDLE NODE_EXTRA_CA_CERTS NIX_PATH NIX_PROFILES
           XDG_DATA_DIRS XDG_CONFIG_DIRS EDITOR PAGER CLAUDE_CODE_AUTO_COMPACT_WINDOW)

  @probe_timeout 5_000

  @slice "joseph-tasks.slice"
  @tasks_max 8192
  @description "Joseph sandboxed task"

  @doc "The path of bubblewrap, or `nil` when no sandbox is set up."
  def command do
    case config()[:command] do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  @doc """
  How `session` is to start: `{:ok, :on | :off, rule}` with the
  setting that decided (`Joseph.Policy.sandboxed?/3`), or
  `{:error, {:policy_unreadable, problems}}`.

  A session that has started in the sandbox stays in it. For any other
  the policy is read now. A policy that cannot be read says nothing about
  the task, so the task does not start, unless no sandbox is set up on
  this machine at all: then the task runs as it always has.
  """
  def decide(%Session{kind: "coordinator"}), do: {:ok, :off, "Joseph's own agent"}
  def decide(%Session{sandbox: true}), do: {:ok, :on, "the session started in the sandbox"}

  def decide(%Session{} = session) do
    workspace = Workspaces.get(session.workspace_id)
    wanted(type(workspace), repo(workspace))
  end

  @doc """
  How a task in a workspace of `type`, in the repository `repo` when it
  has one, is to start, as the policy stands now: what `decide/1` gives.
  It is asked before a task's workspace is made, since a sandboxed task
  on a repository gets a repository of its own and no worktree.

  On a server with a sandbox the policy file itself must be there and
  whole (`Joseph.Policy.load_own/0`).
  """
  def wanted(type, repo) do
    case if(command(), do: Policy.load_own(), else: Policy.load()) do
      {:ok, policy} ->
        if policy.sandbox_problem, do: warn(ignored(policy.sandbox_problem))
        {mode, rule} = Policy.sandboxed?(policy, type, repo)
        {:ok, mode, rule}

      {:error, {:invalid_policy, problems}} ->
        if command(),
          do: {:error, {:policy_unreadable, problems}},
          else: {:ok, :off, "no sandbox is set up"}
    end
  end

  @doc """
  What to say of a `sandbox` section that a server with no sandbox left
  out for a mistake in it (`sandbox_problem` of `Joseph.Policy`).
  """
  def ignored(problem) do
    "The sandbox section of AGENTS.md has a mistake (#{problem}). This server has no " <>
      "sandbox, so the section was left out and the task runs outside one."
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
    workspace = Workspaces.get(session.workspace_id)

    with :ok <- able(adapter, session.harness, type(workspace), workspace && workspace.lane),
         :ok <- own_repository(workspace),
         :ok <- probe(command()) do
      probe_scope()
    end
  end

  @doc """
  Whether a task with the harness `adapter`, called `harness`, could run
  in the sandbox in a workspace of `type` on the lane `lane`: `:ok`, or
  `{:error, reason}` for `explain/1`. Nothing is tried and nothing is
  made, so it can be asked before the task has a workspace.
  """
  def able(adapter, harness, type, lane) do
    cond do
      command() == nil -> {:error, :not_set_up}
      not Harness.sandbox?(adapter) -> {:error, {:harness, harness}}
      type == "repo" and lane == "direct" -> {:error, :direct_lane}
      type == "repo" and not Workspaces.Git.confined?() -> {:error, :no_git_jail}
      true -> :ok
    end
  end

  # A sandboxed task on a repository works in a repository of its own
  # (`Joseph.Workspaces.Copy`). A worktree shares the listed checkout's
  # git folder, which no sandbox is given.
  defp own_repository(%Workspace{type: "repo", copy: false}), do: {:error, :shared_worktree}
  defp own_repository(_workspace), do: :ok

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
  The command that runs a sandbox under the memory limit, to be put
  before bubblewrap's own, or `[]` when there is no limit
  (`:memory_max`). It makes a scope in the user's systemd manager that
  ends when its last process does. One process over the limit is stopped
  and the others go on (`OOMPolicy=continue`): systemd would otherwise
  stop the whole scope, the agent with it.

  Every scope is in one slice (`slice/0`), where the memory of all the
  sandboxed tasks is counted together, and may hold `tasks_max/0`
  processes and threads. The scope is given a description, because
  systemd would otherwise describe it by its command line, which holds
  the task's brief, and write that in the user's journal. It is told to
  leave `$$` and `${NAME}` in the command as they are, which it would
  otherwise replace, in the brief too.
  """
  def scope do
    case memory_max() do
      nil ->
        []

      max ->
        [Keyword.get(config(), :scope) || "systemd-run"] ++
          ~w(--user --scope --quiet --collect --expand-environment=no) ++
          ["--slice=" <> slice(), "--description=" <> @description] ++
          ["-p", "MemoryMax=" <> max, "-p", "MemorySwapMax=0", "-p", "TasksMax=#{tasks_max()}"] ++
          ~w(-p OOMPolicy=continue --)
    end
  end

  @doc """
  The systemd slice of the user's manager that holds every sandbox's
  scope. A memory limit on it (`MemoryMax=`, which the NixOS module sets
  from `services.joseph.sandbox.memoryTotal`) is the most that all the
  sandboxed tasks may hold together.
  """
  def slice, do: @slice

  @doc """
  The most processes and threads one sandbox may have at once. It is far
  more than a build or a test run starts, and far fewer than a program
  that starts copies of itself without end would make.
  """
  def tasks_max, do: @tasks_max

  @doc """
  The most memory a sandbox may hold, as it is set (`:memory_max`): `25%`
  is a quarter of the machine's, `8G` eight gigabytes. `nil` when there is no
  limit.
  """
  def memory_max do
    case config()[:memory_max] do
      max when is_binary(max) and max != "" -> max
      _ -> nil
    end
  end

  @doc """
  The line of shell that lets `scope/0`'s command find the user's
  systemd manager: the server is a system service, and neither it nor
  the tmux server it starts agents from is told where the user's runtime
  folder is.
  """
  def scope_setup,
    do:
      ~S|XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"; export XDG_RUNTIME_DIR| <> "\n"

  # A scope with the limit is made around a program that does nothing, so
  # that a machine whose user has no systemd manager, or a limit systemd
  # cannot read, is found before an agent is started.
  defp probe_scope do
    case scope() do
      [] ->
        :ok

      scope ->
        script = scope_setup() <> ~s(exec "$@")
        args = ["-c", script, "sh"] ++ scope ++ ["true"]

        case Command.run("sh", args, timeout: @probe_timeout, stderr_to_stdout: true, cd: "/") do
          {_output, 0} -> :ok
          {output, _status} -> {:error, no_scope(output)}
          :timeout -> {:error, :no_memory_limit}
        end
    end
  rescue
    ErlangError -> {:error, :no_memory_limit}
  end

  # systemd before 254 does not know the option that keeps it from
  # replacing words in the brief (`scope/0`), and names it in its answer.
  defp no_scope(output),
    do: if(output =~ "expand-environment", do: :old_systemd, else: :no_memory_limit)

  @memory_marker "memory-limit"

  @doc """
  The file in a session's launch folder `runtime_dir` where the launcher
  leaves the number of processes the memory limit stopped, once the
  sandbox has ended (`Joseph.Harness.Tmux.launcher/4`). The task can read
  that folder and cannot write to it.
  """
  def memory_marker(runtime_dir), do: Path.join(runtime_dir, @memory_marker)

  @doc """
  What to tell the user when the agent of `session` has ended by itself:
  that a memory limit stopped processes of the task, when the launcher
  left word of it, or `nil`. The word is two numbers: how many processes
  were stopped, and how often the sandbox's own limit was reached. When
  that was never, it was the limit on all the sandboxed tasks together
  (`slice/0`), which stops the largest process any of them has.

  Nothing is looked up for a task outside the sandbox, and word that
  cannot be read is `nil` as well: the session's process asks while it
  records the exit, and must not end over it.
  """
  def memory_report(%Session{sandbox: true, id: id}) do
    with {:ok, dir} <- Paths.private_dir(Path.join(Paths.get(:runtime), id)),
         marker = memory_marker(dir),
         {:ok, %File.Stat{type: :regular, size: size}} when size in 1..32 <- File.lstat(marker),
         {:ok, text} <- File.read(marker),
         [stopped, own] <- String.split(text),
         {stopped, ""} when stopped > 0 <- Integer.parse(stopped),
         {own, ""} <- Integer.parse(own) do
      "The agent ended, and the sandbox's memory limit had stopped #{stopped} of this " <>
        "task's processes: " <> memory_cause(own) <> "."
    else
      _ -> nil
    end
  end

  def memory_report(%Session{}), do: nil

  defp memory_cause(0),
    do:
      "the sandboxed tasks together needed more memory than they may hold. Run fewer of " <>
        "them at once, or raise the limit on all of them (services.joseph.sandbox.memoryTotal)"

  defp memory_cause(_own),
    do:
      "the task needed more memory than a sandbox may hold" <>
        if(memory_max(), do: " (#{memory_max()})", else: "") <>
        ". Give it less to do at once, or raise the limit " <>
        "(services.joseph.sandbox.memoryMax, or JOSEPH_SANDBOX_MEMORY_MAX)"

  @doc """
  The sandbox for `session`, launched with `context` (`Joseph.Harness`):
  `{:ok, sandbox}`, or `{:error, reason}` for `explain/1`. Makes the
  task's home and temporary folder if they are not there.

  A workspace on a repository has to be a repository of the task's own
  (`Joseph.Workspaces.Copy`). A worktree shares the listed checkout's
  git folder, which no sandbox is given, so the answer for one is
  `{:error, :shared_worktree}`.

  `needs` is what the harness asks for (`c:Joseph.Harness.sandbox_needs/0`):
  folders and files of the user's to read (`:read`) and to write to
  (`:write`), links to make in the task's view (`:links`, as
  `Joseph.Sandbox.Mounts` takes them), and files the server writes for the
  task to read and not change (`:files`, each `{name, text, at}`, with `at`
  in a folder right in the home).

  Nothing the task is given may hold a file with a sign-in kept for
  sandboxed tasks, or the folder of another harness's sign-in, and nothing
  it can write to a link on the way to one. Nor may anything it is given be
  inside such a folder, or be another name for such a file or for one right
  in such a folder. The answer is then
  `{:error, {:holds_sign_in, path, key}}`, with what was to be given and the
  key of the file under
  `config :joseph, Joseph.Sandbox`, or `:claude_login_dir` or
  `:codex_login_dir`. That goes for everything mounted, what every task
  gets from the system included.
  """
  def plan(%Session{} = session, context, needs \\ %{}) do
    workspace = Workspaces.get(session.workspace_id)

    with command when is_binary(command) <- command() || {:error, :not_set_up},
         {:ok, stat} <- stat(),
         socket when is_binary(socket) <- Joseph.MCP.tasks_socket_path() || {:error, :no_socket},
         {:ok, home, tmp} <- folders(session.id),
         {:ok, attachments} <- attach(session.id, Map.get(context, :attachments, [])),
         :ok <- own_repository(workspace),
         write =
           [context.cwd] ++
             List.wrap(context.env["JOSEPH_FILES_DIR"]) ++ Map.get(needs, :write, []),
         :ok <- apart(write),
         {:ok, granted, pins} <- granted(session.id, workspace, needs, write, stat),
         {:ok, files, holders} <- own_files(session.id, home, Map.get(needs, :files, [])) do
      nix = nix_socket()

      spec = %{
        home: {home, user_home()},
        tmp: tmp,
        cwd: context.cwd,
        write: write,
        write_at: granted.write ++ for({from, to, _identity} <- holders, do: {from, to}),
        read:
          [context.runtime_dir, Path.dirname(socket)] ++
            git_files() ++ nix ++ Map.get(needs, :read, []),
        read_at:
          [{attachments, Joseph.Attachments.root()}] ++
            git_settings(session.id) ++ granted.read ++ files,
        links: Map.get(needs, :links, [])
      }

      # The settings the server's own environment gives git pass the same
      # list as the user's files: one of them can hold a credential.
      settings = Enum.filter(ServerEnv.git_settings(), &git_setting?/1)

      env =
        settings
        |> ServerEnv.git_variables()
        |> Map.put("HOME", user_home())
        |> Map.merge(if nix == [], do: %{}, else: %{"NIX_REMOTE" => "daemon"})

      mounts = Mounts.list(spec)

      sandbox = %__MODULE__{
        command: command,
        home: home,
        args: Mounts.args(spec, mounts),
        pass: pass(),
        env: env,
        stat: stat,
        pins: pins ++ for({_from, to, identity} <- holders, do: {to, identity}),
        scope: scope()
      }

      with :ok <- sign_ins_apart(mounts, Map.get(needs, :write, [])),
           :ok <- home_fits(spec),
           do: {:ok, sandbox}
    end
  end

  # The server's files for the task, written beside its home where it
  # cannot change them: `{:ok, files, holders}`, with `{file, at}` for each,
  # to be mounted read-only, and `{folder, at, identity}` for each folder of
  # the home that one goes in. That folder is mounted onto itself: a mount
  # point cannot be renamed or removed, and without that the task could move
  # the whole folder away and make another with a file of its own in it. The
  # rest of what is in the folder stays the task's to write.
  #
  # The folder is the task's, so it is made here and looked at without
  # following a link, and the sandbox compares it with what was seen, as it
  # does the task's other folders (`:pins`).
  defp own_files(session_id, home, files) do
    dir = Path.join(Paths.get(:sandboxes), session_id)

    with {:ok, holders} <- holders(home, files),
         :ok <- each_ok(files, fn {name, text, _at} -> write_own(Path.join(dir, name), text) end) do
      {:ok, for({name, _text, at} <- files, do: {Path.join(dir, name), at}), holders}
    end
  end

  defp write_own(path, text) do
    with {:error, reason} <- Joseph.PrivateFile.write(path, text) do
      log("a file for a sandboxed task could not be written", reason)
      {:error, {:home, reason}}
    end
  end

  defp holders(home, files) do
    names =
      for {_name, _text, at} <- files, uniq: true do
        [name, _file] = at |> Path.relative_to(user_home()) |> Path.split()
        name
      end

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, found} ->
      path = Path.join(home, name)
      _made_or_there = File.mkdir(path)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :directory, major_device: device, inode: inode}} ->
          holder = {path, Path.join(user_home(), name), "#{device}:#{inode}"}
          {:cont, {:ok, found ++ [holder]}}

        _ ->
          {:halt, {:error, :home_changed}}
      end
    end)
  end

  defp each_ok(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The files under `config :joseph, Joseph.Sandbox` that hold a sign-in.
  @sign_in_files ~w(claude_token_file copilot_token_file opencode_auth_file)a

  # A task has the sign-in of its own harness and no other. A file with
  # another's could still be in a folder it is given, by a slip in the
  # settings, so where such a file really is may be in nothing the task would
  # see. In a folder it can write to, no link on the way to the file may be
  # either: the task could change it for one that has the server read another
  # file. In a folder it can only read, a link gives nothing away.
  #
  # What is looked at is `mounts`, the list bubblewrap's options are made
  # from (`Joseph.Sandbox.Mounts.list/1`), the system's own folders and files
  # among it. The folders Claude Code and Codex keep a sign-in in are looked
  # for in the same way, apart from the one the task's own harness asked to
  # write to (`own`).
  #
  # It is looked at both ways, after every link: nothing given may hold the
  # sign-in, and nothing given may be in it. A file given is also compared
  # by what it is, so that a second name for the sign-in file, or for a file
  # right in a sign-in's folder, is found as well.
  defp sign_ins_apart(mounts, own) do
    write = for {:write, from, _to} <- mounts, do: given(from)
    read = for {mode, from, _to} <- mounts, mode in [:read, :read_try], do: given(from)
    own = Enum.map(own, &Dirs.real/1)

    folders =
      for {key, dir} <- [
            claude_login_dir: Harness.ClaudeCode.login_dir(),
            codex_login_dir: Harness.Codex.login_dir()
          ],
          is_binary(dir) and Dirs.real(dir) not in own,
          do: {key, dir}

    Enum.find_value(for(key <- @sign_in_files, do: {key, config()[key]}) ++ folders, :ok, fn
      {key, file} ->
        with file when is_binary(file) and file != "" <- file,
             real = Dirs.real(file),
             names = [real | Dirs.passed(file)],
             ids = identities(real),
             {path, _real, _id} <-
               holding(write, names, real, ids) || holding(read, [real], real, ids) do
          {:error, {:holds_sign_in, path, key}}
        else
          _none -> nil
        end
    end)
  end

  defp holding(given, names, sign_in, ids) do
    Enum.find(given, fn {_path, real, id} ->
      Enum.any?(names, &within?(&1, real)) or within?(real, sign_in) or
        (id != nil and id in ids)
    end)
  end

  defp given(from) do
    real = Dirs.real(from)
    {from, real, identity(real)}
  end

  # What a file is, apart from its names: `nil` for anything else, and for
  # a file with no second name, which nothing else can be.
  defp identity(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, links: links} = stat} when links > 1 ->
        {stat.major_device, stat.minor_device, stat.inode}

      _ ->
        nil
    end
  end

  # The identities to compare a file given with: the sign-in file's, or
  # those of the files right in a sign-in's folder.
  defp identities(real) do
    case File.lstat(real) do
      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(real) do
          {:ok, names} -> for name <- names, id = identity(Path.join(real, name)), do: id
          {:error, _reason} -> []
        end

      _ ->
        List.wrap(identity(real))
    end
  end

  # The task's home is the task's to write, and what it left where one
  # of the user's files is to go (a link, or a file for a folder) would
  # stop bubblewrap before the agent starts, with nothing said to the
  # user. So each place in the home is looked at first: what leads to it
  # must be folders, and what is there must be what bubblewrap made at an
  # earlier launch.
  defp home_fits(%{home: {home, at}} = spec) do
    places =
      for(path <- spec.write ++ spec.read, do: {path, path}) ++
        spec.write_at ++
        spec.read_at ++
        for({target, place} <- spec.links, do: {{:link, target}, place})

    fits? =
      Enum.all?(places, fn {from, place} ->
        place == at or not within?(place, at) or
          fits?(from, home, Path.split(Path.relative_to(place, at)))
      end)

    if fits?, do: :ok, else: {:error, :home_changed}
  end

  defp fits?(from, dir, [name | rest]) do
    path = Path.join(dir, name)

    case {File.lstat(path), rest, from} do
      {{:error, :enoent}, _rest, _from} -> true
      {{:ok, %File.Stat{type: :directory}}, [_ | _], _from} -> fits?(from, path, rest)
      {{:ok, %File.Stat{type: :symlink}}, [], {:link, to}} -> File.read_link(path) == {:ok, to}
      {{:ok, %File.Stat{type: type}}, [], from} when is_binary(from) -> type == kind(from)
      _other -> false
    end
  end

  defp kind(from), do: if(File.dir?(from), do: :directory, else: :regular)

  # The folders the policy gives the task's workspace, each as
  # `{real, path}`: the folder it really is, which is the one that was
  # judged and so the one that is mounted, and the path the policy names,
  # which is where the task finds it. One that is not there, or that
  # would bring in the user's home or the server's own folders, stops the
  # task: it was asked for, so the task is not to run without it, and a
  # slip in the policy is not to undo the sandbox.
  #
  # The folders to write to are recorded, for the launches after this one
  # to judge theirs by (`Joseph.Sandbox.Grants`).
  #
  # Bubblewrap mounts the folders later, by their paths. So each folder's
  # device and inode are taken here, as `pins`, and the sandbox compares
  # them with what it was given before it becomes the agent
  # (`Joseph.Harness.Tmux`): another folder put in the place of one that
  # was judged is a start that fails.
  defp granted(session_id, workspace, needs, write, stat) do
    Grants.locked(fn ->
      with {:ok, policy} <- own_policy(),
           {:ok, held} <- recorded(session_id, Grants.held()),
           written = written(policy, held, needs),
           {:ok, granted} <- grants(policy, workspace, kept(needs), written),
           :ok <- steady(Map.get(needs, :write, []) ++ Map.get(needs, :read, []), written),
           {:ok, pins} <- pins(stat, granted, write),
           given = for({real, _path} <- granted.write, do: real) ++ real_writes(needs),
           {:ok, _} <- recorded(session_id, Grants.record(session_id, given)) do
        {:ok, granted, pins}
      end
    end)
  end

  # `{path, identity}` for each folder of the task's, by the path it has
  # inside. A folder of the policy's is looked at by its real path, and
  # has to be there still, with no link on the way. A test swaps one just
  # before that with a function under `{Sandbox, :before_pins}` in the
  # process's dictionary.
  defp pins(stat, granted, write) do
    granted = granted.write ++ granted.read
    folders = granted ++ for(path <- write, do: {path, path})
    Process.get({__MODULE__, :before_pins}, fn -> :ok end).()

    with {:ok, identities} <- identities(stat, for({from, _to} <- folders, do: from)),
         true <- Enum.all?(granted, fn {real, _path} -> Dirs.real(real) == real end) do
      {:ok, Enum.zip_with(folders, identities, fn {_from, to}, identity -> {to, identity} end)}
    else
      _ -> {:error, :folders_changed}
    end
  end

  defp identities(stat, folders) do
    case Command.run(stat, ["-L", "-c", "%d:%i", "--" | folders], timeout: @probe_timeout) do
      {output, 0} ->
        identities = String.split(output, "\n", trim: true)

        if length(identities) == length(folders) and
             Enum.all?(identities, &(&1 =~ ~r/\A\d+:\d+\z/)),
           do: {:ok, identities},
           else: :error

      _ ->
        :error
    end
  rescue
    ErlangError -> :error
  end

  # The program that reads a folder's identity, outside and inside. It is
  # one of the system's, named by its whole path, so that a folder of the
  # task's on PATH cannot offer another.
  defp stat do
    with path when is_binary(path) <- System.find_executable("stat"),
         folder = path |> Path.dirname() |> Dirs.real(),
         true <- Enum.any?(~w(/nix/store /usr /bin), &within?(folder, &1)) do
      {:ok, Path.join(folder, "stat")}
    else
      _ -> {:error, :no_stat}
    end
  end

  defp own_policy do
    with {:error, {:invalid_policy, problems}} <- Policy.load_own(),
         do: {:error, {:policy_unreadable, problems}}
  end

  defp recorded(_session_id, :ok), do: {:ok, []}
  defp recorded(_session_id, {:ok, held}), do: {:ok, held}

  defp recorded(_session_id, {:error, {:unrecorded, _name}} = error), do: error

  defp recorded(session_id, {:error, reason}) do
    log("the folders tasks may write to could not be read or kept for #{session_id}", reason)
    {:error, {:home, reason}}
  end

  defp grants(policy, workspace, kept, written) do
    policy
    |> Policy.sandbox_folders(repo(workspace))
    |> Enum.reduce_while({:ok, %{read: [], write: []}}, fn {path, access}, {:ok, found} ->
      case grant(path, kept, written) do
        {:ok, real} -> {:cont, {:ok, Map.update!(found, access, &(&1 ++ [{real, path}]))}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # What the harness asks for is mounted by its path, so no task may be
  # able to change where that leads: to write to another folder, or to
  # read a file of the user's that the task was never given.
  defp steady(paths, written) do
    case Enum.find(paths, &through?(&1, written)) do
      nil -> :ok
      path -> {:error, {:needs_through, path}}
    end
  end

  defp real_writes(needs), do: needs |> Map.get(:write, []) |> Enum.map(&Dirs.real/1)

  # A folder is judged by where it really is, with every link in its
  # path followed, and that place is what the task is given. A name on
  # the way to it that is in a folder tasks write to could be made to
  # lead somewhere else by the next start, so such a folder is not given.
  defp grant(path, kept, written) do
    real = Dirs.real(path)

    cond do
      not grantable?(real, kept) -> {:error, {:folder, path}}
      through?(path, written) -> {:error, {:folder_through, path}}
      true -> {:ok, real}
    end
  end

  # The folder may not be one of the folders kept from a task, or hold
  # one. Nor may it lie inside one of those in `:closed`. A folder inside
  # the user's home, or beside the workspaces, is the policy's to give.
  defp grantable?(real, kept) do
    File.dir?(real) and not Enum.any?(kept.all, &within?(&1, real)) and
      not Enum.any?(kept.closed, &within?(real, &1))
  end

  # The folders in which a sandboxed task can change what a name leads
  # to, by where they really are: every folder the policy gives to write
  # to, whichever tasks have it; those a running task was given (`held`),
  # which it keeps when the policy changes; every task's workspace and
  # files; and what the harness asks to write to. The checkout of a direct
  # lane is not one, since no sandboxed task works in it.
  defp written(%Policy{sandbox: %{folders: folders}}, held, needs) do
    grants = for {_name, entries} <- folders, {path, :write} <- entries, do: path

    workspaces =
      for %Workspace{path: path, lane: lane} <- Workspaces.list(),
          is_binary(path) and lane != "direct",
          do: path

    own = [Paths.get(:files), Paths.get(:sandboxes)]
    held ++ real_writes(needs) ++ Enum.map(grants ++ workspaces ++ own, &Dirs.real/1)
  end

  defp through?(path, written), do: Enum.any?(Dirs.passed(path), &inside?(&1, written))

  defp inside?(place, folders),
    do: Enum.any?(folders, &(place != &1 and within?(place, &1)))

  # The folder of the sandboxes' homes has to lie apart from everything
  # this task may write to. Inside such a folder, the task would have
  # every other task's home. Around one, the task's files would be among
  # the homes. The policy's folders are held apart from it by
  # `grantable?/2`.
  defp apart(write) do
    root = Dirs.real(Paths.get(:sandboxes))

    shared? =
      Enum.any?(write, fn path ->
        real = Dirs.real(path)
        within?(root, real) or within?(real, root)
      end)

    if shared?, do: {:error, :sandboxes_shared}, else: :ok
  end

  # What a sandbox is there to keep from a task, by real paths. `:closed`
  # are the folders that hold only what is the server's or another
  # task's: the launch files and sockets, every task's files and
  # attachments, the policy, the vault, the sandboxes' homes, what the
  # harness has asked to write to, and the sign-ins kept for sandboxed
  # tasks, whichever agent they are for. `:all` adds the user's home, the
  # database's folder, and the folders of the workspaces and the scratch
  # space.
  defp kept(needs) do
    closed =
      for(key <- ~w(runtime files uploads config vault sandboxes)a, do: Paths.get(key)) ++
        Map.get(needs, :write, []) ++
        [Harness.ClaudeCode.login_dir(), Harness.Codex.login_dir()] ++
        for(key <- @sign_in_files, do: config()[key])

    open =
      [user_home(), database_dir()] ++ for(key <- ~w(workspaces scratch)a, do: Paths.get(key))

    closed = for path <- closed, is_binary(path), do: Dirs.real(path)
    %{closed: closed, all: closed ++ for(path <- open, is_binary(path), do: Dirs.real(path))}
  end

  defp database_dir do
    case Application.get_env(:joseph, Joseph.Repo, [])[:database] do
      path when is_binary(path) -> Path.dirname(Path.expand(path))
      _ -> nil
    end
  end

  defp within?(path, folder),
    do: path == folder or String.starts_with?(path, String.trim_trailing(folder, "/") <> "/")

  # Git's files of the user's that hold no setting: what to ignore and
  # the attributes of paths. Each is given where it is a plain file, and
  # never the folder, where git also keeps stored credentials.
  defp git_files do
    home = user_home()

    for name <- ~w(.config/git/ignore .config/git/attributes),
        path = Path.join(home, name),
        File.regular?(path),
        do: path
  end

  # The settings of the user's that a task's git is given: who its
  # commits are by, and how git behaves. Each is a name, an address, a
  # word or a number. A setting that can hold a credential (a remote's
  # address, a header, a credential helper) or name a program is not
  # among them, so the user's own files stay out of the sandbox.
  @git_settings ~w(user.name user.email init.defaultbranch pull.rebase pull.ff merge.ff
                   merge.conflictstyle rebase.autostash rebase.autosquash diff.algorithm
                   core.autocrlf core.quotepath fetch.prune)

  # A settings file of the task's own with those settings, written beside
  # its home where it cannot change it, and mounted where git looks for
  # the user's. Nothing is mounted when the user has none of them, and
  # the task may then keep settings of its own.
  defp git_settings(session_id) do
    home = user_home()
    file = Path.join([Paths.get(:sandboxes), session_id, "gitconfig"])

    with {:ok, text} when text != "" <- git_settings_text(home),
         :ok <- Joseph.PrivateFile.write(file, text) do
      [{file, Path.join(home, ".gitconfig")}]
    else
      {:ok, ""} ->
        []

      _error ->
        log("the user's git settings were not given to #{session_id}", "they could not be read")
        []
    end
  end

  # Git reads the file in `.config/git` first and `.gitconfig` after it,
  # and the last value of a setting counts.
  defp git_settings_text(home) do
    files = [Path.join(home, ".config/git/config"), Path.join(home, ".gitconfig")]

    with {:ok, settings} <- read_settings(files) do
      text =
        settings
        |> Enum.filter(&git_setting?/1)
        |> Map.new()
        |> Enum.sort()
        |> Enum.map_join(fn {key, value} ->
          [section, name] = String.split(key, ".", parts: 2)
          "[#{section}]\n\t#{name} = #{quoted(value)}\n"
        end)

      {:ok, text}
    end
  end

  defp read_settings(files) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, found} ->
      case Workspaces.Git.file_settings(file) do
        {:ok, settings} -> {:cont, {:ok, found ++ settings}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp git_setting?({key, value}),
    do: is_binary(key) and String.downcase(key) in @git_settings and plain?(value)

  # One line of text that is not long.
  defp plain?(value),
    do: String.valid?(value) and byte_size(value) <= 1024 and not (value =~ ~r/[\x00-\x1f\x7f]/)

  defp quoted(value),
    do:
      ~s(") <> (value |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))) <> ~s(")

  @doc """
  The user's home folder, whose place a sandboxed task's own takes and
  where the user's settings for git and for a harness are looked for.
  `:user_home` under `config :joseph, Joseph.Sandbox` names another, for
  tests.
  """
  def user_home, do: Keyword.get(config(), :user_home) || System.user_home!()

  @nix_socket "/nix/var/nix/daemon-socket"
  @nix_store "unix://" <> @nix_socket <> "/socket"

  @doc """
  The folder of the Nix daemon's socket, in a list, when a sandboxed task
  may have it, and `[]` otherwise. With it a task can build and fetch
  through the daemon, which runs each build in a sandbox of Nix's own.

  A user Nix trusts can tell the daemon to do anything on the machine, so
  the daemon is asked (`nix store info`), and the socket is given only
  when it answers that the server's user is not trusted. The daemon
  asked is the one behind this socket, named as the store, whatever
  store the server's own settings for Nix make the default. An answer
  from another store, an error, and no answer in time all count as
  trusted.
  """
  def nix_socket do
    with true <- File.exists?(Path.join(@nix_socket, "socket")),
         nix when is_binary(nix) <- Keyword.get(config(), :nix, "nix"),
         %{"trusted" => trusted, "url" => url}
         when trusted in [false, 0] and url in ["daemon", @nix_store] <- nix_info(nix) do
      [@nix_socket]
    else
      _ -> []
    end
  end

  # What `nix store info` says of the daemon behind the socket, or nil.
  # Nix calls that store "daemon" when the socket is where it looks by
  # default, and by its address otherwise. A warning Nix writes beside
  # its answer is read with it and passed over, so it stays out of the
  # server's log.
  defp nix_info(nix) do
    args =
      ~w(--extra-experimental-features nix-command store info --json --store) ++ [@nix_store]

    case Command.run(nix, args, timeout: @probe_timeout, cd: "/", stderr_to_stdout: true) do
      {output, 0} -> output |> String.split("\n", trim: true) |> Enum.find_value(&nix_answer/1)
      {_output, _status} -> nil
      :timeout -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp nix_answer(line) do
    case Jason.decode(line) do
      {:ok, %{} = answer} -> answer
      _ -> nil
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

  # Only a plain file is given, and one that is there already is left. A
  # file that has gone is not there for any agent. Any other error is
  # passed on, so that a task is never told of a file it does not have.
  defp attach_file(from, to) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(from),
         {:to, {:error, :enoent}} <- {:to, File.lstat(to)} do
      with {:error, _reason} <- File.ln(from, to), do: copy(from, to)
    else
      {:ok, _not_a_plain_file} -> :ok
      {:to, {:ok, _there}} -> :ok
      {:error, :enoent} -> :ok
      {:to, error} -> error
      error -> error
    end
  end

  # A copy that broke off is taken away, or the next attempt would take it
  # for the file.
  defp copy(from, to) do
    with {:error, _reason} = error <- File.cp(from, to) do
      File.rm(to)
      error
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
  def pass, do: @pass

  @doc """
  The token in the file `key` names under `config :joseph,
  Joseph.Sandbox`, which a sandboxed agent signs in with: `{:ok, token}`,
  or `:error` when no file is named or it does not hold one line of
  printable characters. It is read at each start, so a new token needs
  no restart.
  """
  def token(key) when is_atom(key) do
    file = config()[key]

    with true <- is_binary(file) and file != "",
         {:ok, %File.Stat{type: :regular, size: size}} when size in 1..4096 <- File.stat(file),
         {:ok, text} <- File.read(file),
         token = String.trim(text),
         true <- token =~ ~r/\A[\x21-\x7e]+\z/ do
      {:ok, token}
    else
      _ -> :error
    end
  end

  @doc """
  Runs a program of the server's over what a sandboxed task left in its
  home, such as its agent's own database, and gives what
  `Joseph.Command.run/3` gives, or `{:error, reason}` when no sandbox can
  be made. What is in that home is the task's to write, settings and
  plugins among it, so a program that reads it runs where the task's own
  programs run and never outside: it sees the task's home and temporary
  folder and the system's programs, and nothing else of the task's, the
  user's or the server's. It has no network, and of the server's
  environment only the names in `pass/0`. Where sandboxes have a memory
  limit it runs in a scope of its own with the same limits as a task
  (`scope/0`), and not in the server's.

  It makes no folder: with the task's gone, as after the archive clean-up,
  the answer is `{:error, :missing}`.

  Its view is checked for sign-ins as a task's is (`plan/3`), and one that
  reaches a sign-in gives `{:error, {:holds_sign_in, path, key}}` and runs
  nothing.

  `:env` in `opts` adds variables, and the other options are those of
  `Joseph.Command.run/3`. `/run` is empty and goes when the program ends, so
  it is the place for what the program would otherwise leave in the home.
  """
  def run_in_home(%Session{sandbox: true, id: id}, program, args, opts \\ []) do
    {more, opts} = Keyword.pop(opts, :env, [])

    with command when is_binary(command) <- command() || {:error, :not_set_up},
         {:ok, home, tmp} <- made_folders(id) do
      at = user_home()

      env =
        [{"HOME", at} | for(name <- pass(), value = System.get_env(name), do: {name, value})] ++
          more

      spec = %{home: {home, at}, tmp: tmp, cwd: at}
      mounts = Mounts.list(spec)

      sandbox =
        [command | Mounts.args(spec, mounts)] ++
          ["--unshare-net", "--clearenv"] ++
          Enum.flat_map(env, fn {name, value} -> ["--setenv", name, value] end) ++
          ["--", program | args]

      # The view is checked as a task's is, in case a sign-in has been put
      # where it reaches since the task was planned.
      with :ok <- sign_ins_apart(mounts, []) do
        case scope() do
          [] ->
            Command.run(hd(sandbox), tl(sandbox), opts)

          scope ->
            Command.run(
              "sh",
              ["-c", scope_setup() <> ~s(exec "$@"), "sh"] ++ scope ++ sandbox,
              opts
            )
        end
      end
    end
  end

  @doc """
  The reason a task could not be sandboxed, in words for the user. Each
  says that nothing was started, since that is what the user needs to
  know first.
  """
  def explain(reason),
    do: "This task has to run in the sandbox, and " <> why(reason) <> ". Nothing was started."

  defp why(:not_set_up),
    do:
      "no sandbox is set up on this server (services.joseph.sandbox.enable, or " <>
        "JOSEPH_TASK_SANDBOX with the path of bubblewrap)"

  defp why(:unusable),
    do: "bubblewrap could not make one on this machine: the server's log may say why"

  defp why({:harness, harness}),
    do:
      "the harness #{harness} cannot run in it. Start the task with one that can, or turn " <>
        "the sandbox off for this kind of task in AGENTS.md"

  defp why(:direct_lane),
    do:
      "a task on a repository's direct lane works in the listed checkout itself, which the " <>
        "sandbox cannot hold apart yet. Give the task a branch, or turn the sandbox off for " <>
        "this repository in AGENTS.md"

  defp why({:policy_unreadable, problems}),
    do:
      "AGENTS.md cannot be read as a policy just now, so the server cannot tell how (" <>
        Enum.join(problems, "; ") <> ")"

  defp why(:no_claude_login),
    do:
      "Claude Code has no sign-in to use there. With a folder for the sign-in " <>
        "(services.joseph.claude.loginDir, or JOSEPH_CLAUDE_LOGIN_DIR) that folder has to " <>
        "be a private one of its own with a sign-in in it, and the server's log says what " <>
        "is wrong with it. Without one, the file for a token " <>
        "(services.joseph.sandbox.claudeTokenFile, or JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE) " <>
        "has to hold one"

  defp why(:claude_settings),
    do:
      "your own rules for Claude Code could not be read from its settings.json (in " <>
        "~/.claude, or in CLAUDE_CONFIG_DIR), so the task would have run without them: the " <>
        "server's log says what is wrong with the file"

  defp why({:claude_mode, mode, switch}),
    do:
      "your own settings for Claude Code turn off the permission mode this server starts " <>
        "tasks in: #{switch} is set in settings.json, and the mode is #{mode}. The task would " <>
        "stop to ask before nearly every step. Take the switch out, or turn the sandbox off " <>
        "for this kind of task in AGENTS.md"

  defp why({:claude_setting, "disableAllHooks"}),
    do:
      "your own settings for Claude Code turn off every hook: disableAllHooks is set in " <>
        "settings.json. That stops the server's own hooks too, which tell it when a turn " <>
        "begins and ends. Take the setting out, or turn the sandbox off for this kind of " <>
        "task in AGENTS.md"

  defp why({:claude_setting, "sandbox"}),
    do:
      "your own settings for Claude Code have limits for its own sandbox: they are under " <>
        "sandbox in settings.json. The server does not carry them into this sandbox, so the " <>
        "task would have run without them. Take them out, or turn this sandbox off for this " <>
        "kind of task in AGENTS.md"

  defp why({:claude_setting, key}),
    do:
      "your own settings for Claude Code keep out the MCP server named joseph, which a task " <>
        "reports through: #{key} in settings.json does. Let that server in there, or turn " <>
        "the sandbox off for this kind of task in AGENTS.md"

  defp why({:holds_sign_in, path, key}),
    do:
      "#{path}, which the task would be given, holds #{sign_in_file(key)} or a link on " <>
        "the way to it, or is in it or another name for it, and a task is to have no " <>
        "sign-in but its own. Keep that sign-in in a folder of its own, apart from what " <>
        "tasks are given"

  defp why(:opencode_import),
    do:
      "OpenCode could not import the sign-in it is given there " <>
        "(services.joseph.sandbox.opencodeAuthFile, or JOSEPH_SANDBOX_OPENCODE_AUTH_FILE). " <>
        "Export it again with the installed OpenCode, and leave what it prints as it is"

  defp why(:opencode_import_timeout),
    do:
      "OpenCode did not finish importing the sign-in it is given there in the time it has " <>
        "for that. The sandbox itself was made. The machine may be busy, so try again. If " <>
        "it happens each time, see whether opencode auth import works outside the sandbox"

  defp why(:no_codex_login),
    do:
      "Codex has no sign-in to use there. The folder for it " <>
        "(services.joseph.codex.loginDir, or JOSEPH_CODEX_LOGIN_DIR) has to be a private " <>
        "one of its own with an auth.json in it, and the server's log says what is wrong " <>
        "with it"

  defp why(:no_copilot_token),
    do:
      "a sandboxed Copilot has nothing to sign in with: no file holds a token for it " <>
        "(services.joseph.sandbox.copilotTokenFile, or JOSEPH_SANDBOX_COPILOT_TOKEN_FILE)"

  defp why(:copilot_token_kind),
    do:
      "the token for a sandboxed Copilot (services.joseph.sandbox.copilotTokenFile, or " <>
        "JOSEPH_SANDBOX_COPILOT_TOKEN_FILE) is not a fine-grained personal access token, " <>
        "which begins github_pat_. Any other kind can open your repositories as well, so " <>
        "make one with the \"Copilot Requests\" permission and nothing else"

  defp why(:no_opencode_login),
    do:
      "a sandboxed OpenCode has nothing to sign in with: no file holds a sign-in exported " <>
        "for it (services.joseph.sandbox.opencodeAuthFile, or JOSEPH_SANDBOX_OPENCODE_AUTH_FILE)"

  defp why({:opencode_login_kind, providers}),
    do:
      "the sign-in file for a sandboxed OpenCode (services.joseph.sandbox.opencodeAuthFile, " <>
        "or JOSEPH_SANDBOX_OPENCODE_AUTH_FILE) holds a sign-in that does not stay good in a " <>
        "copy (#{providers |> Enum.uniq() |> Enum.join(", ")}): a task that renewed it would " <>
        "sign your own OpenCode out. Export only API keys and GitHub Copilot's sign-in"

  defp why({:opencode_login_unusable, providers}),
    do:
      "the sign-in file for a sandboxed OpenCode (services.joseph.sandbox.opencodeAuthFile, " <>
        "or JOSEPH_SANDBOX_OPENCODE_AUTH_FILE) holds a sign-in that OpenCode could not " <>
        "import (#{providers |> Enum.uniq() |> Enum.join(", ")}): each needs an id of its " <>
        "own, a label, whether it is active, and its key or token. Export it again with " <>
        "the installed OpenCode, and leave what it prints as it is"

  defp why(:old_systemd),
    do:
      "its memory limit needs systemd 254 or later, and this machine's is older. Update " <>
        "it, or set no limit (services.joseph.sandbox.memoryMax, or JOSEPH_SANDBOX_MEMORY_MAX)"

  defp why(:no_memory_limit),
    do:
      "its memory limit (services.joseph.sandbox.memoryMax, or JOSEPH_SANDBOX_MEMORY_MAX) " <>
        "could not be set: systemd made no scope with it for the server's user. The user " <>
        "needs a systemd manager of their own that stays up (loginctl enable-linger), and " <>
        "the limit must be one systemd reads, such as 25% or 8G"

  defp why({:folder, path}),
    do:
      "the folder #{path}, which AGENTS.md gives this task (sandbox.folders), is not there " <>
        "or is one a sandbox must not hold: the user's home, the server's own folders, or " <>
        "a folder above them"

  defp why(:no_socket),
    do:
      "the server's socket for tasks could not be opened, so the task could not report: " <>
        "the server's log says why"

  defp why(:not_entered),
    do: "the agent did not start inside it: the server's log may say why"

  defp why(:home_changed),
    do:
      "something in the task's own home folder is in the way of a file of yours that the " <>
        "agent is given: the task put a link or a file where a folder was, or the other " <>
        "way round. The sandbox cannot be made over it, so start a new task"

  defp why({:home, _reason}),
    do: "the server could not make the task's own home folder: its log says why"

  defp why(:no_git_jail),
    do:
      "a sandboxed task on a repository gets a repository of its own, which the server " <>
        "makes and reads with git in a sandbox too, and this server has none for git"

  defp why(:shared_worktree),
    do:
      "its workspace is a worktree of the listed checkout, made before the sandbox was " <>
        "turned on for it. Start the task again, so that it gets a repository of its own"

  defp why({:folder_through, path}),
    do:
      "the folder #{path}, which AGENTS.md gives this task (sandbox.folders), is reached " <>
        "through a folder that tasks can write to: one that AGENTS.md gives to write to, or " <>
        "a task's workspace. A task could put another folder in its place. Give the folder " <>
        "that holds it, or keep it somewhere else. A folder that AGENTS.md no longer gives " <>
        "away counts until the tasks that were given it are archived"

  defp why({:needs_through, path}),
    do:
      "#{path}, which the harness needs (its sign-in, or the user's instructions and " <>
        "settings), is reached through a folder that tasks can write to, so a task could put " <>
        "something else in its place. Keep it somewhere else, or do not give that folder away"

  defp why({:unrecorded, name}),
    do:
      "the task #{name} is still running in a sandbox that an earlier version of the server " <>
        "made, with no record of the folders it may write to. End that task first"

  defp why(:folders_changed),
    do: "a folder it is to have could not be looked at, or changed while it was being checked"

  defp why(:no_stat),
    do:
      "the program stat, which checks the folders a task is given, is not among the " <>
        "system's programs (/nix/store, /usr or /bin)"

  defp why(:sandboxes_shared),
    do:
      "the folder of the sandboxes' homes (services.joseph.paths.sandboxes, or " <>
        "JOSEPH_SANDBOXES_DIR) is inside a folder this task may write to, or holds one, so " <>
        "the task would have other tasks' homes. Move it apart from the workspaces, the " <>
        "files and the repositories"

  defp why(_other), do: "the server could not make one: its log says why"

  defp sign_in_file(:claude_token_file), do: "the file with Claude Code's token"
  defp sign_in_file(:copilot_token_file), do: "the file with Copilot's token"
  defp sign_in_file(:opencode_auth_file), do: "the file with OpenCode's sign-in"
  defp sign_in_file(:claude_login_dir), do: "the folder of Claude Code's sign-in"
  defp sign_in_file(:codex_login_dir), do: "the folder of Codex's sign-in"

  ## The task's folders

  # A session's folder is for the server's user alone, as are the homes
  # in it.
  defp folders(session_id) do
    with {:ok, dir} <- Paths.private_dir(Path.join(Paths.get(:sandboxes), session_id)),
         home = Path.join(dir, "home"),
         tmp = Path.join(dir, "tmp"),
         :ok <- folder(home),
         :ok <- folder(tmp) do
      {:ok, home, tmp}
    else
      {:error, reason} ->
        log("the sandbox's folders for #{session_id} could not be made", reason)
        {:error, {:home, reason}}
    end
  end

  # The same folders as they are, for one who only reads them.
  defp made_folders(session_id) do
    dir = Path.join(Paths.get(:sandboxes), session_id)
    [home, tmp] = for name <- ~w(home tmp), do: Path.join(dir, name)

    if Enum.all?([dir, home, tmp], &match?({:ok, %File.Stat{type: :directory}}, File.lstat(&1))),
      do: {:ok, home, tmp},
      else: {:error, :missing}
  end

  defp folder(path) do
    with :ok <- File.mkdir_p(path), do: File.chmod(path, 0o700)
  end

  defp log(what, reason) when is_binary(reason) do
    require Logger
    Logger.error("Sandbox: #{what}: #{reason}")
  end

  defp log(what, reason) do
    require Logger
    Logger.error("Sandbox: #{what}: #{Joseph.Failure.name(reason)}")
  end

  defp warn(message) do
    require Logger
    Logger.warning(message)
  end

  defp config, do: Application.get_env(:joseph, __MODULE__, [])
end
