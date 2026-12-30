defmodule Joseph.Workspaces.Git.Call do
  @moduledoc """
  The one way the server runs git. `Joseph.Workspaces.Git` has the
  commands, and each of them comes through `run/3`.

  A repository can tell git to run programs, in its configuration, its
  hooks and the files that join a worktree to it. An agent may write to
  all of those, and the server runs git outside whatever the agent is
  held to. So git runs here with none of the repository's programs:

    * The git folders are found by reading files
      (`Joseph.Workspaces.Git.Dirs`) and given to git by name. A worktree
      whose files do not agree is refused.
    * Only the commands in `kind/1` are run.
    * Fixed settings turn off hooks, the file system monitor and
      automatic maintenance, and fixed variables name the programs for
      SSH, passwords and proxies, and the protocols that may be used.
    * What cannot be turned off without knowing its name (filters,
      credential helpers, hooks written as configuration) is looked for
      first with `git config --list`, which runs nothing, and turned off
      by name.
    * With `config :joseph, :git_jail` set to the path of bubblewrap
      (`JOSEPH_GIT_JAIL`, which the NixOS module sets), commands that
      work on local files run in a sandbox. It has no network, no home
      folder and none of the server's environment, and it can read the
      checkout and its git folder alone. A command that has to change
      something can write to that and nothing else. Removing a worktree
      leaves the folders beside it read-only.
    * Paths are given to git with every link followed, so that a folder
      that is a link names the same worktree as git lists.
    * What git prints on its error stream is kept apart from its output,
      so that no line a filter prints is taken for a file name.

  A sandboxed task's own repository (`Joseph.Workspaces.Copy`) is held
  to a stricter rule, because the task wrote every file of it: `run/3`
  is never used on it. `confined/3` runs a few commands on it wholly
  inside the sandbox, with nothing read from it beforehand, and is
  refused where there is no sandbox for git. `with_folder/1` gives a
  folder of the server's own for what carries commits between such a
  repository and the listed checkout.

  For commands that work on local files the user's own configuration
  still counts: their credential helpers, their `core.sshCommand` and the
  files they ignore everywhere. It is the repository's that does not, and
  agents and people who use git in the repository themselves are not
  affected. The sandbox also covers a submodule, which has a
  configuration of its own, and a configuration that changes between the
  look at it and the command.

  Commands that talk to a remote need the network and the user's login,
  so they run outside the sandbox, and never with the repository's
  configuration. Each runs with a git folder of its own, which the server
  writes: a configuration that holds the format version, the extensions
  the repository needs and the one remote with its URL and refspec, and
  links to the repository's objects and refs. Fetch is given the refspec
  itself. The remote's host must be one in `Joseph.Workspaces.Git.Hosts`,
  and git is given the address as `Hosts.check/1` writes it out again,
  never the text the repository holds. None of the folders and files a
  fetch writes in the repository's git folder may be a link.
  A refusal is in the server's own words, since the repository's text can
  end up in a task's brief; what exactly was wrong goes to the log.
  The global configuration is not read, apart from the user's credential
  helpers and SSH command; settings an operator needs, such as a proxy or
  a certificate, come from `GIT_CONFIG_*` variables in the server's
  environment. With the sandbox set, the folder is in a mount of its own,
  read-only and out of every other process's reach. The files of SSH's
  configuration that belong to root are mounted there as checked copies,
  since SSH refuses them otherwise (`Joseph.Workspaces.Git.Ssh`). Without
  the sandbox the folder is a private one in the temporary folder, which
  other processes of the same user could change while git runs.

  With a sandbox set that does not work, the commands fail. They are
  never run without it instead.
  """

  require Logger

  alias Joseph.{Command, ServerEnv}
  alias Joseph.Workspaces.Copy
  alias Joseph.Workspaces.Git.{Dirs, Hosts, Ssh}

  # Git runs a hook that its configuration defines when `hook.<event>` is
  # enabled, whatever `core.hooksPath` says. These are the events the
  # commands below can cause.
  @events ~w(post-checkout post-index-change post-merge pre-auto-gc pre-merge-commit
             reference-transaction post-rewrite pre-commit commit-msg prepare-commit-msg)

  @settings [
              {"core.fsmonitor", "false"},
              {"core.hooksPath", "/var/empty"},
              {"core.alternateRefsCommand", "true"},
              {"submodule.recurse", "false"},
              {"gc.auto", "0"},
              {"maintenance.auto", "false"}
            ] ++ for(event <- @events, do: {"hook.#{event}.enabled", "false"})

  # Git must not ask for anything, take locks it can do without, or fetch
  # an object that is missing.
  @variables [
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_OPTIONAL_LOCKS", "0"},
    {"GIT_NO_LAZY_FETCH", "1"},
    {"GIT_CONFIG_PARAMETERS", nil}
  ]

  @protocols "file:git:http:https:ssh"

  @type kind :: :read | :write | :move | :network

  @doc """
  Runs git with `args` for the checkout at `dir`, or for no repository
  when `dir` is `nil`, and gives what `Joseph.Command.run/3` does, or
  `{:refused, reason}` when the checkout is not one to run git in.
  `:timeout` is the limit in milliseconds. `:address` is an address that
  `address/3` gave, for a command that talks to a remote: git then uses
  that one, whatever the settings say by now.
  """
  @spec run(String.t() | nil, [String.t()], keyword()) ::
          Command.result() | {:refused, String.t()}
  def run(dir, args, opts) do
    kind = kind(args)
    args = real_paths(args)
    timeout = Keyword.fetch!(opts, :timeout)

    with {:ok, dirs} <- dirs(dir),
         {:ok, others} <- others(args),
         {:ok, config} <- config([dirs | others], timeout),
         :ok <- allowed(args, config) do
      command(kind, dirs, args, config, Keyword.take(opts, [:timeout, :address]))
    end
  end

  @doc """
  The one address that the server pushes to for `remote` of the checkout
  at `dir`, as `{:ok, address}`, or `{:refused, reason}` when it has none
  to push to.

  It is the address the remote is fetched from, with the rewrites that
  the system's and the server's own settings ask for
  (`url.<base>.insteadOf`) already made, and the host is checked after
  them. A caller asks once and gives the answer to each command of one
  push (`run/3`'s `:address`), so that what it learnt of the remote and
  what it sends concern the same one.
  """
  @spec address(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:refused, String.t()} | :timeout
  def address(dir, remote, opts) do
    timeout = Keyword.fetch!(opts, :timeout)

    with {:ok, dirs} when dirs != nil <- dirs(dir),
         {:ok, config} <- config([dirs], timeout),
         {:ok, url} <- remote_url(config, remote, dirs, "push"),
         {:ok, url} <- config |> rewrites() |> rewritten(url) |> Hosts.check(),
         :ok <- receiver("push", url),
         do: {:ok, url}
  end

  # What git makes of an address by `url.<base>.insteadOf`: the longest
  # beginning that matches is replaced. The commands that are then given
  # the address have no such setting to rewrite it with again
  # (`own_settings/2`).
  defp rewritten(rules, url) do
    case rules
         |> Enum.filter(fn {start, _base} -> String.starts_with?(url, start) end)
         |> Enum.max_by(fn {start, _base} -> byte_size(start) end, fn -> nil end) do
      nil ->
        url

      {start, base} ->
        base <> binary_part(url, byte_size(start), byte_size(url) - byte_size(start))
    end
  end

  defp rewrites(config) do
    for {key, value} <- system_settings(config) ++ ServerEnv.git_settings(),
        [_, base] <- [Regex.run(~r/\Aurl\.(.*)\.insteadof\z/is, key)],
        value != "",
        do: {value, base}
  end

  defp system_settings(config), do: for({"system", key, value} <- config, do: {key, value})

  # The settings of the system and the server for a command that talks to a
  # remote. With an address given, git is to use that one and no other: it
  # reads no system file, and gets that file's settings here with the rules
  # that rewrite addresses left out. What the file includes is in the list
  # already, so the includes go too.
  defp own_settings(_theirs, nil), do: {[], ServerEnv.git_settings()}

  defp own_settings(theirs, _address) do
    kept =
      for {key, value} <- system_settings(theirs) ++ ServerEnv.git_settings(),
          not (String.downcase(key) =~ ~r/\A(url|include|includeif)\./),
          do: {key, value}

    {[{"GIT_CONFIG_NOSYSTEM", "1"}], kept}
  end

  # What the server runs in a repository it only ever sees confined.
  @confined ~w(init remote fetch checkout bundle status rev-parse for-each-ref rev-list update-ref
               ls-files fsck hash-object)

  # Reads the settings a repository has, and changes none.
  @local_settings ["config", "--local", "--list", "-z"]

  @doc """
  Runs git with `args` in the repository at `dir`, inside a sandbox that
  holds that one folder and nothing else of the machine: no network, no
  home, no other repository and none of the user's settings. It is how
  the server runs git on a sandboxed task's own repository, which the
  task wrote every file of, and how it moves commits between that
  repository and the listed checkout
  (`Joseph.Workspaces.Copy`).

  Nothing is read from `dir` before the sandbox is up, and no git runs
  outside it, so there is no setting, link or hook in the repository
  that the server acts on with its own reach. Without a sandbox for git
  (`config :joseph, :git_jail`) the answer is `{:refused, reason}`.

  Options:

    * `:timeout`, the limit in milliseconds
    * `:write`: `:none` (the default) binds the folder read-only and
      `:all` lets git write in it. The other two are for the listed
      checkout, whose git folder may be elsewhere, as a linked worktree's
      is, or borrow objects from another repository: `:listed` binds all
      of these read-only, and `:git` lets git write in the git folders
    * `:folder`, `{:read, path}` or `{:write, path}`: one more folder to
      see, for what carries commits from one repository to the other
  """
  @spec confined(String.t(), [String.t()], keyword()) ::
          Command.result() | {:refused, String.t()}
  def confined(dir, [command | _] = args, opts)
      when command in @confined or args == @local_settings do
    timeout = Keyword.fetch!(opts, :timeout)
    dir = Dirs.real(dir)

    with jail when is_binary(jail) <- jail() || {:refused, "the server has no sandbox for git"},
         {:ok, folders} <- confined_folders(dir, Keyword.get(opts, :write, :none)) do
      git = Dirs.real(git())
      folder = List.wrap(Keyword.get(opts, :folder))

      # What comes into the listed checkout is checked object by object,
      # as a careful remote checks a push: it is there that a commit is
      # later read with the server's own reach.
      settings =
        if opts[:write] == :git, do: @settings ++ [{"fetch.fsckObjects", "true"}], else: @settings

      variables =
        @variables ++
          Map.to_list(ServerEnv.git_variables(settings)) ++
          [
            {"PATH", Path.dirname(git)},
            {"HOME", "/var/empty"},
            {"LC_ALL", "C.UTF-8"},
            {"GIT_CONFIG_NOSYSTEM", "1"},
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            # A bundle is fetched from a file, and from nowhere else.
            {"GIT_ALLOW_PROTOCOL", "file"},
            {"GIT_COMMITTER_NAME", "Joseph"},
            {"GIT_COMMITTER_EMAIL", "joseph@localhost"}
          ]

      apart(
        jail,
        (~w(--die-with-parent --unshare-all --clearenv --dev /dev --tmpfs /tmp --dir /var/empty) ++
           Enum.flat_map(~w(/nix/store /usr /bin /lib /lib64), &["--ro-bind-try", &1, &1]) ++
           binds(folders ++ folder) ++
           for({name, value} when is_binary(value) <- variables, do: ["--setenv", name, value]))
        |> List.flatten()
        |> Kernel.++(["--", git, "-C", dir | args]),
        cd: "/",
        timeout: timeout
      )
    end
  end

  defp confined_folders(dir, write) do
    cond do
      not match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)) ->
        {:refused, "not a folder: #{dir}"}

      write == :none ->
        {:ok, [{:read, dir}]}

      write == :all ->
        {:ok, [{:write, dir}]}

      true ->
        with {:ok, dirs} <- dirs(dir) do
          how = if write == :git, do: :write, else: :read
          read = for path <- [dir, dirs.work_tree | borrowed(dirs)], path, do: {:read, path}
          {:ok, read ++ for(path <- [dirs.git_dir, dirs.common_dir], do: {how, Dirs.real(path)})}
        end
    end
  end

  @doc """
  Runs `fun` with a new folder that only the server's user can open, and
  removes it afterwards with what is in it.
  """
  @spec with_folder((String.t() -> result)) :: result | {:refused, String.t()} when result: var
  def with_folder(fun), do: private_folder(fun)

  @doc """
  The settings in `file`, a configuration file of the user's own, with
  those of the files it includes: `{:ok, [{key, value}]}` in the order
  git reads them, none for a file that is not there, or `:error`. Git
  starts no program to read a file's settings.
  """
  @spec file_settings(String.t(), pos_integer()) :: {:ok, [{String.t(), String.t()}]} | :error
  def file_settings(file, timeout) do
    if File.regular?(file) do
      # Without `:stderr_to_stdout`, so that no warning is read as a setting.
      case Command.run("git", ["config", "--file", file, "--includes", "--list", "-z"],
             cd: "/",
             env: @variables,
             timeout: timeout
           ) do
        {output, 0} -> {:ok, output |> String.split("\0", trim: true) |> Enum.map(&setting/1)}
        _failed_or_timeout -> :error
      end
    else
      {:ok, []}
    end
  rescue
    # Git is not there, or cannot be run.
    ErlangError -> :error
  end

  @doc """
  What a command does, which decides how it runs: `:read` and `:write` in
  the sandbox, `:move` and `:network` outside it. Moving a worktree is a
  rename, which a sandbox made of separate mounts cannot do, and it reads
  nothing in the checkout. Any other command raises: add it here once it
  is known what programs it can start.
  """
  @spec kind([String.t()]) :: kind()
  def kind(["worktree", "list" | _]), do: :read
  def kind(["worktree", name | _]) when name in ~w(add remove), do: :write
  def kind(["worktree", "move" | _]), do: :move
  def kind(["remote"]), do: :read
  def kind(["remote", "get-url" | _]), do: :read
  def kind(["merge" | _]), do: :write
  def kind([name | _]) when name in ~w(fetch ls-remote push), do: :network

  def kind([name | _])
      when name in ~w(check-ref-format for-each-ref rev-list rev-parse show-ref status
                      symbolic-ref),
      do: :read

  def kind(args),
    do: raise(ArgumentError, "the server does not run git #{Enum.join(Enum.take(args, 2), " ")}")

  # The sandbox is made of the folders' real paths, and git writes the
  # path it is given in the repository's list, so it is given the same.
  defp real_paths(["worktree", "add" | rest]), do: ["worktree", "add" | real_target(rest)]
  defp real_paths(["worktree", "remove", path]), do: ["worktree", "remove", Dirs.real(path)]

  defp real_paths(["worktree", "move", from, to]),
    do: ["worktree", "move", Dirs.real(from), Dirs.real(to)]

  defp real_paths(args), do: args

  defp real_target(["-b", branch | rest]), do: ["-b", branch | real_target(rest)]
  defp real_target(["-" <> _ = option | rest]), do: [option | real_target(rest)]
  defp real_target([path | rest]), do: [Dirs.real(path) | rest]
  defp real_target([]), do: []

  defp dirs(nil), do: {:ok, nil}

  defp dirs(dir) do
    case Dirs.find(dir) do
      {:ok, dirs} ->
        {:ok, dirs}

      {:error, :none} ->
        {:refused, "not a git repository: #{dir}"}

      # The reason can hold a path a task wrote, so it goes to the log, and
      # the refusal is in the server's words alone.
      {:error, reason} ->
        Logger.warning("Git was not run in #{dir}: #{reason}")
        {:refused, "the files that join the checkout to its repository do not agree"}
    end
  end

  # `worktree remove` runs git in the worktree as well, which has links
  # and may have settings of its own.
  defp others(["worktree", "remove", path]) do
    if File.dir?(path) do
      with {:ok, dirs} <- dirs(path), do: {:ok, [dirs]}
    else
      {:ok, []}
    end
  end

  defp others(_args), do: {:ok, []}

  # Every setting git would read, as `{scope, key, value}`, in its order.
  defp config([nil], _timeout), do: {:ok, []}

  defp config(all, timeout) do
    Enum.reduce_while(all, {:ok, []}, fn dirs, {:ok, found} ->
      # Without `:stderr_to_stdout`, so that no warning is read as a setting.
      case Command.run("git", ["config", "--list", "--show-scope", "-z"],
             cd: "/",
             env: @variables ++ location(dirs),
             timeout: timeout
           ) do
        {output, 0} ->
          settings = settings(output)

          case readable(settings, dirs, timeout) do
            :ok -> {:cont, {:ok, found ++ settings}}
            refused_or_timeout -> {:halt, refused_or_timeout}
          end

        {_output, _status} ->
          {:halt, {:refused, "the git configuration could not be read"}}

        :timeout ->
          {:halt, :timeout}
      end
    end)
  end

  # Git leaves out the settings of a repository it will not read, such as
  # one with an extension it does not know, and says so only as a warning.
  # With none of the repository's own settings found, git is asked why, so
  # that the refusal says so and not that a remote is missing.
  defp readable(settings, dirs, timeout) do
    if Enum.any?(settings, &match?({"local", _key, _value}, &1)) do
      :ok
    else
      case Command.run("git", ["rev-parse", "--git-dir"],
             cd: "/",
             env: @variables ++ location(dirs),
             timeout: timeout,
             stderr_to_stdout: true
           ) do
        {_output, 0} ->
          :ok

        # Git's words can quote the repository's configuration, so they go
        # to the log alone.
        {output, _status} ->
          why = output |> String.split() |> Enum.take(40) |> Enum.join(" ")
          Logger.warning("Git does not read the repository at #{top(dirs)}: #{why}")
          {:refused, "git does not read the repository's configuration"}

        :timeout ->
          :timeout
      end
    end
  end

  defp settings(output) do
    output
    |> String.split("\0", trim: true)
    |> Enum.chunk_every(2, 2, :discard)
    |> Enum.map(fn [scope, setting] ->
      {key, value} = setting(setting)
      {scope, key, value}
    end)
  end

  # A name with no value at all means "true".
  defp setting(setting) do
    case String.split(setting, "\n", parts: 2) do
      [key, value] -> {key, value}
      [key] -> {key, "true"}
    end
  end

  # `remotes.<name>` makes one name stand for several remotes, each of
  # which git fetches from in a command of its own, without the options
  # this one was given.
  defp allowed([name | _] = args, config) when name in ~w(fetch ls-remote push) do
    groups = for {_scope, "remotes." <> group, _value} <- config, do: group

    if Enum.any?(groups, &(&1 in args)),
      do: {:refused, "the remote is a group of remotes, which the server does not talk to"},
      else: :ok
  end

  defp allowed(_args, _config), do: :ok

  defp command(:network, dirs, args, config, opts),
    do: remote_command(dirs, args, config, opts[:address], opts[:timeout])

  defp command(kind, dirs, args, config, opts) do
    timeout = opts[:timeout]
    jail = jail()
    args = harden(args)

    if kind in [:read, :write] and jail do
      jailed(jail, kind, dirs, args, config, timeout)
    else
      with_env(git(), ["-C", top(dirs) | args], environment(dirs, config), timeout)
    end
  end

  defp git, do: System.find_executable("git") || raise(ErlangError, original: :enoent)

  @doc "Whether a sandbox for git is set up, which `confined/3` needs."
  def confined?, do: jail() != nil

  defp jail do
    case Application.get_env(:joseph, :git_jail) do
      jail when jail in [nil, "", false] -> nil
      jail -> jail
    end
  end

  # The program that checks signatures is named by the repository.
  defp harden(["merge" | rest]), do: ["merge", "--no-verify-signatures" | rest]
  defp harden(args), do: args

  defp top(nil), do: "/"
  defp top(%Dirs{work_tree: nil, git_dir: git_dir}), do: git_dir
  defp top(%Dirs{work_tree: work_tree}), do: work_tree

  defp location(nil), do: []

  defp location(%Dirs{} = dirs) do
    [
      {"GIT_DIR", dirs.git_dir},
      {"GIT_COMMON_DIR", dirs.common_dir},
      {"GIT_WORK_TREE", dirs.work_tree}
    ]
  end

  ## Outside the sandbox

  defp environment(dirs, config) do
    {own, theirs} = Enum.split_with(config, &planted?/1)

    # After the settings the server was itself started with, so that these
    # have the last word.
    settings = ServerEnv.git_settings() ++ @settings ++ undo(own, theirs)

    @variables ++
      location(dirs) ++
      Map.to_list(ServerEnv.git_variables(settings)) ++
      [
        {"GIT_ALLOW_PROTOCOL", variable("GIT_ALLOW_PROTOCOL") || @protocols},
        {"GIT_SSH_COMMAND", ssh_command(theirs)},
        # Set and empty, these two mean that there is no such program.
        {"GIT_ASKPASS", variable("GIT_ASKPASS") || last(theirs, "core.askpass") || ""},
        {"GIT_PROXY_COMMAND", variable("GIT_PROXY_COMMAND") || ""}
      ]
  end

  # Whether a setting comes from the repository and not from the user, the
  # system or the server's own environment.
  defp planted?({scope, _key, _value}), do: scope not in ~w(system global command)

  defp ssh_command(theirs) do
    ssh = variable("GIT_SSH")

    variable("GIT_SSH_COMMAND") || last(theirs, "core.sshcommand") ||
      (ssh && Joseph.Workspaces.SshCommand.shell_quote(ssh)) || "ssh"
  end

  defp variable(name) do
    if not ServerEnv.own?(name), do: System.get_env(name)
  end

  defp last(config, key) do
    config |> Enum.filter(&(elem(&1, 1) == key)) |> List.last() |> then(&(&1 && elem(&1, 2)))
  end

  # The settings that take back what the repository's configuration names,
  # leaving what the user's own does.
  defp undo(own, theirs) do
    keys = own |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    filters =
      for name <- names(keys, "filter."),
          {field, none} <- [{"clean", ""}, {"smudge", ""}, {"process", ""}, {"required", "false"}],
          key = "filter.#{name}.#{field}",
          do: {key, last(theirs, key) || none}

    hooks = for name <- names(keys, "hook."), do: {"hook.#{name}.enabled", "false"}

    filters ++ hooks ++ helpers(Enum.filter(keys, &helper?/1), theirs)
  end

  # The names between `prefix` and the last dot. A name can have dots.
  defp names(keys, prefix) do
    for ^prefix <> _ = key <- keys,
        rest = String.replace_prefix(key, prefix, ""),
        [_field | [_ | _] = name] <- [rest |> String.split(".") |> Enum.reverse()],
        uniq: true,
        do: name |> Enum.reverse() |> Enum.join(".")
  end

  # Helpers add up, and an empty one clears those before it. So clear them
  # all, whether or not any were found, and then name the user's again.
  defp helpers(keys, theirs) do
    Enum.map(Enum.uniq(["credential.helper" | keys]), &{&1, ""}) ++
      for({_scope, key, value} <- theirs, helper?(key), do: {key, value})
  end

  defp helper?(key),
    do: String.starts_with?(key, "credential.") and String.ends_with?(key, ".helper")

  ## Talking to a remote

  # `fetch` and `ls-remote` read none of the repository's configuration.
  # They run with a git folder of the server's making: a configuration it
  # writes, with the remote's address and nothing else of the
  # repository's, and links to the repository's objects and refs, which
  # are what a fetch reads and writes. With a sandbox the folder is made
  # inside it, on a file system of its own that is read-only once made,
  # so nothing outside can change it while git runs. Without one it is a
  # folder in the server's temporary folder, which a program running as
  # the server's user could still change during the fetch.
  @private_dir "/dev/joseph-git"
  @error_output 65_536
  @links ~w(objects refs logs packed-refs reftable shallow)

  defp remote_command(nil, _args, _config, _address, _timeout),
    do: {:refused, "the server talks to a remote only from a repository"}

  defp remote_command(dirs, [command | _] = args, config, address, timeout) do
    {own, theirs} = Enum.split_with(config, &planted?/1)

    with {:ok, options, remote, rest} <- remote_args(args),
         {:ok, url} <-
           if(address, do: {:ok, address}, else: remote_url(config, remote, dirs, command)),
         {:ok, url} <- Hosts.check(url),
         :ok <- receiver(command, url),
         :ok <- unlinked(dirs.common_dir),
         {:ok, text} <- private_config(own, config, remote, url) do
      args =
        case command do
          "fetch" ->
            # With a refspec given, git also refuses a group of remotes.
            ["fetch", "--upload-pack=git-upload-pack", "--no-recurse-submodules"] ++
              ["--no-write-fetch-head" | options] ++ ["--", remote | refspecs(remote, options)]

          "ls-remote" ->
            ["ls-remote", "--upload-pack=git-upload-pack" | options] ++ ["--", remote | rest]

          "push" ->
            # The one commit, to the one branch, and with no `+`: the
            # remote refuses a push that would take commits away. The
            # commit is named by its id, so what is sent is what the
            # caller checked, wherever a branch has moved since. The
            # `^{commit}` has git read it as an id even where a branch or
            # a tag has that name. No tag goes with it, whatever
            # `push.followTags` says.
            [commit, branch] = rest

            ["push", "--receive-pack=git-receive-pack", "--recurse-submodules=no"] ++
              ["--no-verify", "--no-follow-tags", "--porcelain", "--", remote] ++
              ["#{commit}^{commit}:refs/heads/#{branch}"]
        end

      links =
        for name <- @links,
            path = Path.join(dirs.common_dir, name),
            # Git locks the packed refs to take a ref away, packed or not, and
            # the lock goes beside the file that the link names.
            name == "packed-refs" or exists?(path),
            do: {name, path}

      # Git rewrites the remote's own address by the server's rules.
      used = if address, do: url, else: config |> rewrites() |> rewritten(url)
      variables = remote_environment(theirs, address, used)

      with {:ok, variables, files} <- connection(url, theirs, variables),
           do: run_remote(jail(), text, links, files, args, variables, timeout)
    end
  end

  # A host that is down can take the connection and never answer it, and a
  # task's start waits for the fetch. So connecting has a limit of its own,
  # shorter than the command's: SSH is given one unless its configuration
  # has one or goes through a proxy, and for the protocols git has no such setting for the server
  # connects once itself first. Also gives the files of SSH's configuration
  # that the sandbox needs a copy of (`Joseph.Workspaces.Git.Ssh`).
  defp connection(url, theirs, variables) do
    limit = Application.get_env(:joseph, :git_connect_timeout, 10_000)

    cond do
      Hosts.host(url) == :local ->
        {:ok, variables, []}

      url =~ ~r{\A(https?|git)://} ->
        if not proxy?(theirs) and silent?(url, limit),
          do: {"the remote's host took no connection in #{limit} ms: Connection timed out", 128},
          else: {:ok, variables, []}

      true ->
        {_, command} = List.keyfind(variables, "GIT_SSH_COMMAND", 0)
        found = Ssh.look(command, url, variables)
        seconds = max(div(limit, 1000), 1)

        command =
          if found.connect_timeout?,
            do: command <> " -o ConnectTimeout=#{seconds}",
            else: command

        {:ok, List.keystore(variables, "GIT_SSH_COMMAND", 0, {"GIT_SSH_COMMAND", command}),
         found.files}
    end
  end

  # Whether the host lets a connection wait until the limit, at every kind
  # of address it has. Any other answer, a refusal for one, is git's to
  # give.
  defp silent?(url, limit) do
    {:host, host} = Hosts.host(url)
    %URI{port: port, scheme: scheme} = URI.parse(url)
    port = port || if(scheme == "git", do: 9418)

    if port == nil do
      false
    else
      Enum.reduce_while([:inet, :inet6], false, fn family, silent? ->
        case :gen_tcp.connect(String.to_charlist(host), port, [family, active: false], limit) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            {:halt, false}

          {:error, reason} ->
            {:cont, silent? or reason in [:timeout, :etimedout]}
        end
      end)
    end
  end

  # With a proxy it is the proxy that connects, so nothing is tried. The
  # settings git reads here are the system's and the server's own.
  defp proxy?(theirs) do
    system = for {"system", key, value} <- theirs, do: {key, value}

    Enum.any?(
      ~w(http_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY GIT_PROXY_COMMAND),
      &(variable(&1) not in [nil, ""])
    ) or
      Enum.any?(system ++ ServerEnv.git_settings(), fn {key, _value} ->
        String.downcase(key) =~ ~r/\A(http\..*proxy|core\.gitproxy)\z/
      end)
  end

  defp refspec(remote), do: "+refs/heads/*:refs/remotes/#{remote}/*"

  # A fetch that prunes is the server's own look at the remote
  # (`Joseph.Workspaces.Git.look/2`): it writes under the names below and
  # nowhere else, so pruning there takes away nothing that anyone but the
  # server put there.
  defp refspecs(remote, options) do
    if "--prune" in options,
      do: for(kind <- ~w(heads tags), do: "+refs/#{kind}/*:#{seen(remote)}#{kind}/*"),
      else: [refspec(remote)]
  end

  @doc """
  Where the listed checkout keeps the branches (`heads/`) and tags
  (`tags/`) of `remote` as the server last saw them there, for the
  repositories it makes for sandboxed tasks.
  """
  def seen(remote), do: "refs/joseph/remote/#{remote}/"

  # A repository on this machine that takes a push runs its own hooks to
  # do so, as the server's user and outside any sandbox, and whoever can
  # write to that repository wrote them. So the server pushes to a host
  # and never to a path. `config :joseph, :git_push_local` lets the tests
  # push to one.
  defp receiver("push", url) do
    if Hosts.host(url) == :local and !Application.get_env(:joseph, :git_push_local, false),
      do: {:refused, "the server does not push to a repository on this machine"},
      else: :ok
  end

  defp receiver(_command, _url), do: :ok

  # A fetch writes the repository's objects, its remote-tracking refs and
  # their logs, through the links above, and git follows a link it finds
  # on the way, out of the repository and anywhere the server can write.
  # So each folder and file it writes to, or reads to write the next, must
  # not be a link: the folders it writes in, what is in them one level
  # down, and every name under `refs/remotes` and `logs/refs/remotes`.
  #
  # The check is made just before git runs, and a task that swaps a folder
  # for a link in the moment between the two still gets past it.
  @written ~w(objects objects/pack objects/info refs refs/remotes refs/joseph logs logs/refs
              logs/refs/remotes logs/refs/joseph packed-refs reftable shallow)
  @listed ~w(objects objects/pack objects/info reftable)
  @walked ~w(refs/remotes refs/joseph logs/refs/remotes logs/refs/joseph)
  @most_walked 100_000

  defp unlinked(common_dir) do
    paths =
      Enum.map(@written, &Path.join(common_dir, &1)) ++
        Enum.flat_map(@listed, &listing(Path.join(common_dir, &1)))

    with :ok <- no_link(paths),
         {:ok, _left} <-
           Enum.reduce_while(@walked, {:ok, @most_walked}, fn name, {:ok, left} ->
             case walk(Path.join(common_dir, name), left) do
               {:ok, left} -> {:cont, {:ok, left}}
               refused -> {:halt, refused}
             end
           end) do
      :ok
    end
  end

  defp listing(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.map(names, &Path.join(dir, &1))
      {:error, _} -> []
    end
  end

  defp no_link(paths) do
    case Enum.find(paths, &link?/1) do
      nil -> :ok
      path -> linked(path)
    end
  end

  # Every name under `dir`, which is looked at and never followed.
  defp walk(_dir, left) when left <= 0,
    do: {:refused, "the repository has more remote refs than the server looks through"}

  defp walk(dir, left) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :symlink}} ->
        linked(dir)

      {:ok, %File.Stat{type: :directory}} ->
        Enum.reduce_while(listing(dir), {:ok, left - 1}, fn path, {:ok, left} ->
          case walk(path, left) do
            {:ok, left} -> {:cont, {:ok, left}}
            refused -> {:halt, refused}
          end
        end)

      _file_or_none ->
        {:ok, left - 1}
    end
  end

  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp linked(path) do
    Logger.warning("The server's git did not talk to a remote, because #{path} is a link")
    {:refused, "the repository's git folder has a link where a fetch would write"}
  end

  # The options, the remote's name and what follows it. A fetch takes the
  # remote's name alone. A push takes no option of the caller's, and the
  # remote's name, one commit's id and one branch's name, which is all it
  # pushes. The caller has had git check the branch's name
  # (`Joseph.Workspaces.Git.valid_branch?/1`), as it was checked when the
  # branch was made; here it only has to be nothing a refspec reads as
  # more than a name.
  defp remote_args(["push", "--", remote, commit, branch]) do
    if name?(remote) and commit =~ ~r/\A([0-9a-f]{40}|[0-9a-f]{64})\z/ and plain?(branch),
      do: {:ok, [], remote, [commit, branch]},
      else: {:refused, "the server does not push a branch, or to a remote, with such a name"}
  end

  defp remote_args(["push" | _]) do
    raise ArgumentError,
          "git push takes --, the remote, one commit and one branch, and nothing else"
  end

  defp remote_args([command | args]) do
    case Enum.split_while(args, &(&1 != "--")) do
      {options, ["--", remote | rest]} when command == "ls-remote" or rest == [] ->
        if name?(remote),
          do: {:ok, options, remote, rest},
          else: {:refused, "the server does not fetch from a remote with such a name"}

      _ ->
        raise ArgumentError, "git #{command} takes the remote after --"
    end
  end

  defp name?(name) do
    name =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]*(\/[A-Za-z0-9_][A-Za-z0-9_.-]*)*\z/ and
      not String.contains?(name, "..")
  end

  defp plain?(branch) do
    branch != "" and not String.starts_with?(branch, "-") and
      not String.contains?(branch, "..") and
      not (branch =~ ~r/[\x00-\x20\x7f:*?\[\\^~]/)
  end

  # The address a fetch uses, which is the remote's first. An empty one
  # takes back those before it. A path is taken from the top of the
  # checkout, as git does, since the command does not run there.
  #
  # A push goes to that same address and to no other. What the server
  # knows of the remote it asked at that address: which branch is its
  # default, and which repository a pull request belongs to. So a remote
  # with an address of its own for pushes is not pushed to.
  defp remote_url(config, remote, dirs, command) do
    key = "remote.#{remote}."

    addresses = fn name ->
      Enum.reduce(config, [], fn
        {_scope, ^name, ""}, _urls -> []
        {_scope, ^name, url}, urls -> urls ++ [url]
        _setting, urls -> urls
      end)
    end

    pushes = if command == "push", do: addresses.(key <> "pushurl"), else: []
    urls = addresses.(key <> "url")

    cond do
      last(config, key <> "vcs") ->
        {:refused, "the remote is reached through a helper, which the server does not use"}

      urls == [] ->
        {:refused, "the remote has no address"}

      pushes != [] ->
        {:refused,
         "the remote has an address of its own for pushes (remote.#{remote}.pushurl), and " <>
           "the server pushes only to the address it fetches from"}

      true ->
        url = hd(urls)

        if Hosts.host(url) == :local and not String.starts_with?(url, "file:"),
          do: {:ok, Path.expand(url, top(dirs))},
          else: {:ok, url}
    end
  end

  # The configuration of the server's git folder: what git needs to read
  # the repository's objects and refs, and the remote.
  defp private_config(own, config, remote, url) do
    version = last(own, "core.repositoryformatversion") || "0"

    found = for {_scope, "extensions." <> name, value} <- own, do: {name, value}

    with true <-
           version in ["0", "1"] || {:refused, "the repository's format is not one git reads"},
         {:ok, extensions} <- extensions(found, version) do
      promisor? = List.keyfind(extensions, "partialclone", 0) == {"partialclone", remote}
      filter = last(config, "remote.#{remote}.partialclonefilter")

      remote_settings =
        [{"url", url}, {"fetch", refspec(remote)}] ++
          if(promisor?, do: [{"promisor", "true"}], else: []) ++
          if(promisor? and filter, do: [{"partialclonefilter", filter}], else: [])

      sections = [
        {"core",
         [{"repositoryformatversion", version}, {"bare", "true"}, {"logallrefupdates", "true"}]},
        {"extensions", extensions},
        {"remote \"#{remote}\"", remote_settings}
      ]

      text =
        for {section, settings} <- sections, settings != [] do
          [
            "[",
            section,
            "]\n"
            | for({key, value} <- settings, do: ["\t", key, " = ", quote_value(value), "\n"])
          ]
        end

      if Enum.any?(remote_settings, fn {_key, value} -> value =~ ~r/[\x00-\x1f\x7f]/ end),
        do: {:refused, "the remote's settings hold characters the server does not pass on"},
        else: {:ok, IO.iodata_to_binary(text)}
    end
  end

  # The extensions of the repository that the server's git folder keeps.
  # Each one git 2.56.1 knows is decided here:
  #
  #   * kept, since a fetch needs them to read and write the objects and
  #     refs: `objectformat`, `compatobjectformat` and `refstorage`, and
  #     `partialclone` and `preciousobjects`, which version 0 knows too;
  #   * left out, since they mean nothing to a fetch in that folder:
  #     `noop` and `noop-v1`, `worktreeconfig` (a worktree's own
  #     configuration, which the folder does not have), `relativeworktrees`
  #     (how worktrees are linked, and the fetch writes to none) and
  #     `submodulepathconfig` (where submodules are kept, and the fetch
  #     goes into none).
  #
  # Any other is refused in a repository of version 1, as git refuses it.
  # Version 0 has git ignore a name it does not know and refuse one that
  # only version 1 has, and so does the server.
  @v0_extensions ~w(noop preciousobjects partialclone worktreeconfig)
  @skipped_extensions ~w(noop noop-v1 worktreeconfig relativeworktrees submodulepathconfig)
  @v1_extensions @v0_extensions ++
                   ~w(noop-v1 objectformat compatobjectformat refstorage relativeworktrees submodulepathconfig)

  defp extensions(found, version) do
    found
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reduce_while({:ok, []}, fn {name, value}, {:ok, kept} ->
      case extension(name, value, version) do
        :keep ->
          {:cont, {:ok, [{name, value} | kept]}}

        :skip ->
          {:cont, {:ok, kept}}

        {:refused, _reason} = refused ->
          # The name is the repository's, so it goes to the log alone.
          Logger.warning(
            "The server's git did not fetch for a repository with extensions.#{name}"
          )

          {:halt, refused}
      end
    end)
  end

  defp extension(name, value, version) do
    cond do
      version == "0" and name in @v1_extensions and name not in @v0_extensions ->
        {:refused, "the repository is of version 0 and uses an extension git refuses there"}

      version == "0" and name not in @v0_extensions ->
        :skip

      name not in @v1_extensions ->
        {:refused, "the repository uses an extension the server does not know"}

      name in @skipped_extensions ->
        :skip

      valid_extension?(name, value) ->
        :keep

      true ->
        {:refused, "the repository has an extension with a value the server does not know"}
    end
  end

  defp valid_extension?(name, value) when name in ~w(objectformat compatobjectformat),
    do: value in ~w(sha1 sha256)

  defp valid_extension?("refstorage", value), do: value in ~w(files reftable)

  defp valid_extension?("partialclone", value),
    do: value =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9_.\/-]*\z/

  defp valid_extension?("preciousobjects", value),
    do: value in ~w(true false yes no on off 1 0)

  defp quote_value(value),
    do:
      ~s(") <> (value |> String.replace("\\", "\\\\") |> String.replace(~s("), ~s(\\"))) <> ~s(")

  defp exists?(path), do: match?({:ok, _}, File.lstat(path))

  # The user's own credential helpers, which are in the global
  # configuration, given to git as the server's settings: git reads no
  # global configuration here, so nothing else in that file counts.
  defp remote_environment(theirs, address, url) do
    users =
      for {"global", "credential." <> _ = key, value} <- theirs,
          String.ends_with?(key, ~w(.helper .username .usehttppath)),
          do: {key, value}

    {no_system, own} = own_settings(theirs, address)
    settings = own ++ users ++ @settings

    @variables ++
      no_system ++
      [{"GIT_WORK_TREE", nil}, {"GIT_COMMON_DIR", nil}, {"GIT_CONFIG_GLOBAL", "/dev/null"}] ++
      Map.to_list(ServerEnv.git_variables(settings)) ++
      [
        # `Git.fetch_or_refused/2` reads what went wrong in English.
        {"LC_ALL", "C.UTF-8"},
        {"LANGUAGE", nil},
        {"GIT_ALLOW_PROTOCOL", protocols(url)},
        {"GIT_SSH_COMMAND", ssh_command(theirs)},
        # Set and empty, these two mean that there is no such program.
        {"GIT_ASKPASS", variable("GIT_ASKPASS") || last(theirs, "core.askpass") || ""},
        {"GIT_PROXY_COMMAND", variable("GIT_PROXY_COMMAND") || ""}
      ]
  end

  # Git follows a redirect to any protocol it may use. From an `https://`
  # address that must not be `http`, where nothing proves which server
  # answers. A remote whose own address is `http://` is still reached.
  defp protocols(url) do
    allowed = variable("GIT_ALLOW_PROTOCOL") || @protocols

    if url =~ ~r/\Ahttps:/i,
      do: allowed |> String.split(":") |> Enum.reject(&(&1 == "http")) |> Enum.join(":"),
      else: allowed
  end

  # In a sandbox that sees the whole machine, as the user's login and SSH
  # need it to, but has a git folder of its own. The configuration comes
  # in on a pipe, so that no file of it is there to be changed first.
  #
  # So do the copies of SSH's files, each from the file itself, which the
  # shell opens. Only bash can name a descriptor above 9.
  defp run_remote(jail, text, links, files, args, variables, timeout) when is_binary(jail) do
    {shell, most} =
      case System.find_executable("bash") do
        nil -> {["sh"], 6}
        bash -> {[bash, "--posix"], 100}
      end

    if length(files) > most,
      do: Logger.warning("SSH reads more configuration files than the server's git can copy")

    files = files |> Enum.take(most) |> Enum.with_index(4)

    wrapper =
      Enum.map_join(files, fn {_path, fd} -> ~s(exec #{fd}<"$1"; shift\n) end) <>
        ~s(printf '%s' "$JOSEPH_GIT_CONFIG_TEXT" | exec "$@" 3<&0 </dev/null)

    argv =
      ["--die-with-parent", "--dev-bind", "/", "/"] ++
        hidden() ++
        ["--dev", "/dev", "--tmpfs", @private_dir] ++
        [
          "--file",
          "3",
          @private_dir <> "/config",
          "--symlink",
          "refs/heads/main",
          @private_dir <> "/HEAD"
        ] ++
        Enum.flat_map(links, fn {name, path} ->
          ["--symlink", path, Path.join(@private_dir, name)]
        end) ++
        Enum.flat_map(files, fn {path, fd} -> ["--ro-bind-data", "#{fd}", path] end) ++
        ["--remount-ro", @private_dir, "--unsetenv", "JOSEPH_GIT_CONFIG_TEXT", "--", git() | args]

    with_env(
      hd(shell),
      tl(shell) ++ ["-c", wrapper, "sh"] ++ Enum.map(files, &elem(&1, 0)) ++ [jail | argv],
      [{"GIT_DIR", @private_dir}, {"JOSEPH_GIT_CONFIG_TEXT", text} | variables],
      timeout
    )
  end

  defp run_remote(nil, text, links, _files, args, variables, timeout) do
    private_folder(fn dir -> run_in(dir, text, links, args, variables, timeout) end)
  end

  # The repositories of sandboxed tasks, which git with the server's reach
  # never has in view (`Joseph.Workspaces.Copy.root/0`), once there is one.
  defp hidden do
    if Copy.claimed?(), do: ["--tmpfs", Dirs.real(Copy.root())], else: []
  end

  defp run_in(dir, text, links, args, variables, timeout) do
    with :ok <- File.write(Path.join(dir, "config"), text, [:exclusive]),
         :ok <- File.ln_s("refs/heads/main", Path.join(dir, "HEAD")),
         :ok <-
           Enum.reduce_while(links, :ok, fn {name, path}, :ok ->
             case File.ln_s(path, Path.join(dir, name)) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end) do
      with_env(git(), args, [{"GIT_DIR", dir} | variables], timeout)
    else
      {:error, reason} ->
        {:refused, "the server could not make a git folder: #{:file.format_error(reason)}"}
    end
  end

  # A new folder that only the server's user can enter, removed after
  # `fun` has run with it. A name that is taken is never used.
  defp private_folder(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "joseph-git-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    case File.mkdir(dir) do
      :ok ->
        try do
          case File.chmod(dir, 0o700) do
            :ok -> fun.(dir)
            {:error, reason} -> folder_refused(reason)
          end
        after
          File.rm_rf(dir)
        end

      {:error, reason} ->
        folder_refused(reason)
    end
  end

  defp folder_refused(reason),
    do: {:refused, "the server could not make a folder for git: #{:file.format_error(reason)}"}

  # A program is not started with a variable that is set and empty,
  # because a port takes that for one to remove, so `env` sets those.
  defp with_env(program, args, variables, timeout) do
    {empty, variables} = Enum.split_with(variables, &match?({_name, ""}, &1))

    apart("env", for({name, ""} <- empty, do: name <> "=") ++ [program | args],
      cd: "/",
      env: variables,
      timeout: timeout
    )
  end

  # Runs a program with what it writes to its error output kept apart
  # from its output, which is read as git's answer: a warning, or what a
  # program the repository names prints, is never taken for a file name
  # or a ref. The error output is given back only when the command fails,
  # first and no more than 64 KB of it.
  #
  # The error output comes back through a pipe, never a file, and the
  # shell keeps the first 64 KB of it and throws the rest away. It
  # writes that after the output, followed by its length, so that
  # both come down the one pipe that `Command.run/3` reads.
  @trailer 11

  @apart """
  exec 2>/dev/null
  set -o pipefail || exit 125
  exec 4>&1
  e=$("$@" 2>&1 >&4 4>&- | { head -c #{@error_output}; cat >/dev/null; echo .; } 4>&-)
  s=$?
  e=${e%.}
  exec 4>&-
  printf '%s\\n%010d' "$e" "$(printf '%s' "$e" | wc -c)"
  exit "$s"
  """

  defp apart(program, args, opts) do
    case Command.run("sh", ["-c", @apart, "sh", program | args], opts) do
      {output, status} -> parted(output, status)
      :timeout -> :timeout
    end
  end

  defp parted(output, status) do
    size = byte_size(output)

    with true <- size >= @trailer,
         "\n" <> digits <- binary_part(output, size - @trailer, @trailer),
         {length, ""} when length >= 0 and length <= size - @trailer and length <= @error_output <-
           Integer.parse(digits) do
      rest = size - @trailer - length
      errors = binary_part(output, rest, length)
      output = binary_part(output, 0, rest)

      if status == 0, do: {output, 0}, else: {errors <> output, status}
    else
      # Cut short, as when the output passed `Command.run/3`'s limit.
      _ -> {output, if(status == 0, do: 1, else: status)}
    end
  end

  ## In the sandbox

  defp jailed(jail, kind, dirs, args, config, timeout) do
    git = Dirs.real(git())
    {own, theirs} = Enum.split_with(config, &planted?/1)
    {ignored, ignore_binds} = ignored(own, theirs)

    settings = passed(own, theirs) ++ ignored ++ @settings ++ undo(own, [])

    variables =
      @variables ++
        location(dirs) ++
        Map.to_list(ServerEnv.git_variables(settings)) ++
        [
          {"PATH", Path.dirname(git)},
          {"HOME", "/var/empty"},
          {"LC_ALL", "C.UTF-8"},
          {"GIT_CONFIG_NOSYSTEM", "1"},
          {"GIT_CONFIG_GLOBAL", "/dev/null"},
          {"GIT_ALLOW_PROTOCOL", ""},
          # For the reflog, which records who moved a branch.
          {"GIT_COMMITTER_NAME", "Joseph"},
          {"GIT_COMMITTER_EMAIL", "joseph@localhost"}
        ]

    case make_target(args) do
      {:error, path, reason} ->
        {"fatal: could not create directory '#{path}': #{:file.format_error(reason)}\n", 128}

      {:ok, made} ->
        result = jailed(jail, kind, dirs, args, variables, ignore_binds, timeout)
        # `rmdir` takes an empty folder only, so a checkout that is there stays.
        if made && not match?({_, 0}, result), do: File.rmdir(made)
        result
    end
  end

  defp jailed(jail, kind, dirs, args, variables, ignore_binds, timeout) do
    apart(
      jail,
      (~w(--die-with-parent --unshare-all --clearenv --dev /dev --tmpfs /tmp --dir /var/empty) ++
         Enum.flat_map(~w(/nix/store /usr /bin /lib /lib64), &["--ro-bind-try", &1, &1]) ++
         binds(ignore_binds ++ folders(kind, dirs, args)) ++
         for({name, value} when is_binary(value) <- variables, do: ["--setenv", name, value]))
      |> List.flatten()
      |> Kernel.++(["--", Dirs.real(git()), "-C", top(dirs) | args]),
      cd: "/",
      timeout: timeout
    )
  end

  # `worktree add` is given an empty folder to fill, since the sandbox can
  # only be given a folder that exists.
  defp make_target(["worktree", "add" | rest]) do
    path = target(rest)

    cond do
      File.exists?(path) ->
        {:ok, nil}

      true ->
        case File.mkdir_p(path) do
          :ok -> {:ok, path}
          {:error, reason} -> {:error, path, reason}
        end
    end
  end

  defp make_target(_args), do: {:ok, nil}

  # The path among the arguments of `worktree add`.
  defp target(["-b", _branch | rest]), do: target(rest)
  defp target(["-" <> _ | rest]), do: target(rest)
  defp target([path | _]), do: path

  defp folders(_kind, nil, _args), do: []

  defp folders(:read, dirs, args) do
    read = [dirs.work_tree, dirs.git_dir, dirs.common_dir | borrowed(dirs)]
    for(path <- read, path, do: {:read, path}) ++ listed(args, dirs)
  end

  defp folders(:write, dirs, args) do
    write =
      case args do
        ["worktree", "add" | rest] -> [target(rest)]
        # The worktree's own folder goes too, when it is there.
        ["worktree", "remove", path] -> if File.dir?(path), do: [Path.dirname(path)], else: []
        ["merge" | _] -> [dirs.work_tree]
      end

    for(path <- [dirs.work_tree | borrowed(dirs)], path, do: {:read, path}) ++
      for(path <- [dirs.git_dir, dirs.common_dir | write], path, do: {:write, Dirs.real(path)}) ++
      beside(args)
  end

  # The folder a removed worktree is in is open to writing, so that git
  # can take the worktree out of it, and the others in it, which are
  # other tasks' worktrees, are mounted over it read-only. A link among
  # them leads to nothing in the sandbox but what is mounted already.
  defp beside(["worktree", "remove", path]) do
    parent = Path.dirname(path)

    case File.ls(parent) do
      {:ok, names} ->
        for name <- names,
            other = Path.join(parent, name),
            other != path,
            match?(
              {:ok, %File.Stat{type: type}} when type in [:directory, :regular],
              File.lstat(other)
            ),
            do: {if(whole?(other), do: :hide, else: :keep), other}

      {:error, _} ->
        []
    end
  end

  defp beside(_args), do: []

  # The server puts only worktrees there, whose `.git` is a file. A whole
  # repository is somebody else's, or a sandboxed task's from before those
  # had a folder of their own, and git does not get to see it.
  defp whole?(folder),
    do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(Path.join(folder, ".git")))

  # `worktree list` says which worktrees have gone, so it has to see that
  # the others are there. Each is known by its `.git` file, which is all
  # that is shown of it.
  defp listed(["worktree", "list" | _], dirs) do
    for file <- Path.wildcard(Path.join(dirs.common_dir, "worktrees/*/gitdir")),
        {:ok, text} <- [
          small_file(dirs.common_dir, [
            "worktrees",
            file |> Path.dirname() |> Path.basename(),
            "gitdir"
          ])
        ],
        path = text |> String.trim_trailing("\n") |> Path.expand(Path.dirname(file)),
        Path.basename(path) == ".git",
        match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)),
        do: {:read, path}
  end

  defp listed(_args, _dirs), do: []

  @doc """
  The object folders of other repositories that the one with `dirs`
  borrows from (`objects/info/alternates`), and those that they do.
  """
  def borrowed(dirs), do: borrowed([Path.join(dirs.common_dir, "objects")], [], 5)

  defp borrowed([], found, _depth), do: found
  defp borrowed(_objects, found, 0), do: found

  defp borrowed(objects, found, depth) do
    next =
      for folder <- objects,
          {:ok, text} <- [small_file(folder, ["info", "alternates"])],
          line <- String.split(text, "\n", trim: true),
          not String.starts_with?(line, "#"),
          path = line |> Path.absname(folder) |> Dirs.real(),
          path not in found,
          Path.basename(path) == "objects",
          File.dir?(path) and File.exists?(Path.join(Path.dirname(path), "HEAD")),
          uniq: true,
          do: path

    borrowed(next, found ++ next, depth - 1)
  end

  # A file a task can write to, which may have been made large, or a FIFO
  # that would never be read to its end.
  defp small_file(folder, names),
    do: Joseph.VerifiedFile.read_whole(Dirs.real(folder), names, 8_192, hard_links: true)

  # Outer folders first, since a later mount covers an earlier one. What
  # is in a folder that can be written to needs no mount of its own.
  defp binds(folders) do
    written = for {:write, path} <- folders, do: path

    folders
    |> Enum.reject(fn {mode, path} ->
      mode not in [:keep, :hide] and
        Enum.any?(written, &(within?(path, &1) and (mode == :read or path != &1)))
    end)
    |> Enum.uniq()
    |> Enum.sort_by(fn {_mode, path} -> byte_size(path) end)
    |> Enum.flat_map(fn
      {:read, path} -> ["--ro-bind", path, path]
      {:keep, path} -> ["--ro-bind-try", path, path]
      {:hide, path} -> ["--tmpfs", path]
      {:write, path} -> ["--bind", path, path]
    end)
  end

  defp within?(path, folder), do: path == folder or String.starts_with?(path, folder <> "/")

  # The user's settings for line ends, unless the repository has its own.
  defp passed(own, theirs) do
    for key <- ~w(core.autocrlf core.eol core.quotepath),
        last(own, key) == nil,
        value = last(theirs, key),
        do: {key, value}
  end

  # The list of files the user ignores everywhere, so that they do not
  # count as work that is not committed.
  defp ignored(own, theirs) do
    file =
      case last(theirs, "core.excludesfile") do
        nil ->
          Path.join(System.get_env("XDG_CONFIG_HOME") || Path.expand("~/.config"), "git/ignore")

        file ->
          Path.expand(file)
      end

    file = Dirs.real(file)

    if last(own, "core.excludesfile") == nil and File.regular?(file),
      do: {[{"core.excludesFile", file}], [{:read, file}]},
      else: {[], []}
  end
end
