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
    * a few of the user's git settings, to read, in a file the server
      writes for it: the name and address for its commits and some plain
      choices of how git behaves, and none that can hold a credential or
      name a program. The user's own settings files are not there;
    * the folders the policy gives its workspace (`sandbox.folders`), to
      read, or to write to where the policy says so;
    * what its harness needs of the user's (`c:Joseph.Harness.sandbox_needs/0`):
      for Claude Code and for Codex the sign-in's folder, and the user's
      instructions and settings, to read;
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
  alias Joseph.Sandbox.Mounts
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.Git.Dirs
  alias Joseph.Workspaces.Workspace

  @enforce_keys [:command, :home, :args]
  defstruct [:command, :home, :args, pass: [], env: %{}, scope: []]

  @typedoc """
  What a launcher needs to start an agent in the sandbox: bubblewrap's
  path, the task's home, the options that mount its view (`:args`), the
  names of the variables to pass on from the tmux server (`:pass`) and
  the variables the sandbox sets itself (`:env`): `HOME`, and git's
  settings as the server's environment has them, with git's own
  housekeeping off, since the repository's shared folder cannot be
  written to. `:scope` is the command that runs the sandbox under the
  memory limit (`scope/0`).
  """
  @type t :: %__MODULE__{
          command: String.t(),
          home: String.t(),
          args: [String.t()],
          pass: [String.t()],
          env: %{String.t() => String.t()},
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
        with :ok <- probe(command()), do: probe_scope()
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
  the task's brief, and write that in the user's journal.
  """
  def scope do
    case memory_max() do
      nil ->
        []

      max ->
        [Keyword.get(config(), :scope) || "systemd-run"] ++
          ~w(--user --scope --quiet --collect) ++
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
          {_output, _status} -> {:error, :no_memory_limit}
          :timeout -> {:error, :no_memory_limit}
        end
    end
  rescue
    ErlangError -> {:error, :no_memory_limit}
  end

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
  """
  def memory_report(%Session{id: id}) do
    marker = memory_marker(Paths.session_dir(:runtime, id))

    with {:ok, %File.Stat{type: :regular, size: size}} when size in 1..32 <- File.lstat(marker),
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

  The git folders of a worktree are taken from what the server knows:
  the worktree must be a linked one of the listed repository, by the
  files that join them (`Joseph.Workspaces.Git.Dirs`), and the folders
  mounted must be real folders. The task can write to those files, so
  one it has pointed elsewhere mounts nothing.

  `needs` is what the harness asks for (`c:Joseph.Harness.sandbox_needs/0`):
  folders and files of the user's to read (`:read`) and to write to
  (`:write`), and links to make in the task's view (`:links`, as
  `Joseph.Sandbox.Mounts` takes them).
  """
  def plan(%Session{} = session, context, needs \\ %{}) do
    workspace = Workspaces.get(session.workspace_id)

    with command when is_binary(command) <- command() || {:error, :not_set_up},
         socket when is_binary(socket) <- Joseph.MCP.tasks_socket_path() || {:error, :no_socket},
         {:ok, home, tmp} <- folders(session.id),
         {:ok, attachments} <- attach(session.id, Map.get(context, :attachments, [])),
         {:ok, git} <- git(workspace),
         {:ok, granted} <- granted(workspace, needs) do
      nix = nix_socket()

      spec = %{
        home: {home, user_home()},
        tmp: tmp,
        cwd: context.cwd,
        write:
          [context.cwd | git.write] ++
            List.wrap(context.env["JOSEPH_FILES_DIR"]) ++
            granted.write ++ Map.get(needs, :write, []),
        read:
          git.read ++
            [context.runtime_dir, Path.dirname(socket)] ++
            git_files() ++ nix ++ granted.read ++ Map.get(needs, :read, []),
        read_at: [{attachments, Joseph.Attachments.root()}] ++ git_settings(session.id),
        links: Map.get(needs, :links, [])
      }

      git = ServerEnv.git_settings() ++ [{"maintenance.auto", "false"}, {"gc.auto", "0"}]

      env =
        git
        |> ServerEnv.git_variables()
        |> Map.put("HOME", user_home())
        |> Map.merge(if nix == [], do: %{}, else: %{"NIX_REMOTE" => "daemon"})

      sandbox = %__MODULE__{
        command: command,
        home: home,
        args: Mounts.args(spec),
        pass: pass(),
        env: env,
        scope: scope()
      }

      with :ok <- home_fits(spec), do: {:ok, sandbox}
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
      for(path <- Map.get(spec, :write, []) ++ Map.get(spec, :read, []), do: {path, path}) ++
        Map.get(spec, :read_at, []) ++
        for({target, place} <- Map.get(spec, :links, []), do: {{:link, target}, place})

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

  # The folders the policy gives the task's workspace. One that is not
  # there, or that would bring in the user's home or the server's own
  # folders, stops the task: it was asked for, so the task is not to run
  # without it, and a slip in the policy is not to undo the sandbox.
  defp granted(workspace, needs) do
    with {:ok, policy} <- Policy.load(),
         folders = Policy.sandbox_folders(policy, repo(workspace)),
         kept = kept(needs),
         nil <- Enum.find(folders, fn {path, _access} -> not grantable?(path, kept) end) do
      {:ok,
       %{
         read: for({path, :read} <- folders, do: path),
         write: for({path, :write} <- folders, do: path)
       }}
    else
      {:error, _reason} -> {:error, :policy_unreadable}
      {path, _access} -> {:error, {:folder, path}}
    end
  end

  # A folder is judged by where it really is, with every link in its
  # path followed. It may not be one of the folders kept from a task, or
  # hold one. Nor may it lie inside one of those in `:closed`. A folder
  # inside the user's home, or beside the workspaces, is the policy's to
  # give.
  defp grantable?(path, kept) do
    real = Dirs.real(path)

    File.dir?(real) and not Enum.any?(kept.all, &within?(&1, real)) and
      not Enum.any?(kept.closed, &within?(real, &1))
  end

  # What a sandbox is there to keep from a task, by real paths. `:closed`
  # are the folders that hold only what is the server's or another
  # task's: the launch files and sockets, every task's files and
  # attachments, the policy, the vault, the sandboxes' homes, and what
  # the harness has asked to write to, which for Claude Code is the
  # sign-in. `:all` adds the user's home, the database's folder, and the
  # folders of the workspaces and the scratch space.
  defp kept(needs) do
    closed =
      for(key <- ~w(runtime files uploads config vault sandboxes)a, do: Paths.get(key)) ++
        Map.get(needs, :write, [])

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
        |> Enum.filter(fn {key, value} -> key in @git_settings and plain?(value) end)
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

  @doc """
  The folder of the Nix daemon's socket, in a list, when a sandboxed task
  may have it, and `[]` otherwise. With it a task can build and fetch
  through the daemon, which runs each build in a sandbox of Nix's own.

  A user Nix trusts can tell the daemon to do anything on the machine, so
  the daemon is asked (`nix store info`), and the socket is given only
  when it answers that the server's user is not trusted. No answer counts
  as trusted.
  """
  def nix_socket do
    with true <- File.exists?(Path.join(@nix_socket, "socket")),
         nix when is_binary(nix) <- Keyword.get(config(), :nix, "nix"),
         {:ok, %{"trusted" => trusted}} when trusted in [false, 0] <- nix_info(nix) do
      [@nix_socket]
    else
      _ -> []
    end
  end

  defp nix_info(nix) do
    args = ~w(--extra-experimental-features nix-command store info --json)

    case Command.run(nix, args, timeout: @probe_timeout, cd: "/") do
      {output, 0} -> Jason.decode(output)
      {_output, _status} -> :error
      :timeout -> :error
    end
  rescue
    ErlangError -> :error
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
  Whether `path` is really inside the home of the sandbox of the session
  `session_id`, with every link on the way followed. The task can write
  to that home, so a file an adapter finds there by name may be reached
  through a link the task made, to a file that is not its own.
  """
  def inside_home?(session_id, path) do
    home = Dirs.real(home(session_id))
    String.starts_with?(Dirs.real(path), home <> "/")
  end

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
  """
  def run_in_home(%Session{sandbox: true, id: id}, program, args, opts \\ []) do
    with command when is_binary(command) <- command() || {:error, :not_set_up},
         {:ok, home, tmp} <- folders(id) do
      at = user_home()

      env = [{"HOME", at} | for(name <- pass(), value = System.get_env(name), do: {name, value})]

      sandbox =
        [command | Mounts.args(%{home: {home, at}, tmp: tmp, cwd: at})] ++
          ["--unshare-net", "--clearenv"] ++
          Enum.flat_map(env, fn {name, value} -> ["--setenv", name, value] end) ++
          ["--", program | args]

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

  defp why(:policy_unreadable),
    do: "AGENTS.md cannot be read as a policy just now, so the server cannot tell whether it must"

  defp why(:no_claude_login),
    do:
      "Claude Code has no sign-in to use there: the sign-in's own folder " <>
        "(services.joseph.claude.loginDir, or JOSEPH_CLAUDE_LOGIN_DIR) is not set or holds " <>
        "no sign-in, and neither does the file for a token " <>
        "(services.joseph.sandbox.claudeTokenFile, or JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE)"

  defp why(:no_codex_login),
    do:
      "Codex has no sign-in to use there: the sign-in's own folder " <>
        "(services.joseph.codex.loginDir, or JOSEPH_CODEX_LOGIN_DIR) is not set or holds " <>
        "no auth.json"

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
    do: "the server's socket for tasks is off, so the task could not report"

  defp why(:home_changed),
    do:
      "something in the task's own home folder is in the way of a file of yours that the " <>
        "agent is given: the task put a link or a file where a folder was, or the other " <>
        "way round. The sandbox cannot be made over it, so start a new task"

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
         :ok <- folder(home),
         :ok <- folder(tmp) do
      {:ok, home, tmp}
    else
      {:error, reason} ->
        log("the sandbox's folders for #{session_id} could not be made", reason)
        {:error, {:home, reason}}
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
