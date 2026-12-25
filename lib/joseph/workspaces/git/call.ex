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
      something can write to that and nothing else.

  The user's own configuration still counts: their credential helpers,
  their `core.sshCommand` and the files they ignore everywhere. It is
  the repository's that does not, and agents and people who use git in
  the repository themselves are not affected.

  The sandbox also covers a submodule, which has a configuration of its
  own, and a configuration that changes between the look at it and the
  command. Commands that talk to a remote need the network and the user's
  login, so they run outside it. They use no filters, and what they do
  use is set whatever the look finds.

  With a sandbox set that does not work, the commands fail. They are
  never run without it instead.
  """

  require Logger

  alias Joseph.{Command, ServerEnv}
  alias Joseph.Workspaces.Git.Dirs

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
  `:timeout` is the limit in milliseconds.
  """
  @spec run(String.t() | nil, [String.t()], keyword()) ::
          Command.result() | {:refused, String.t()}
  def run(dir, args, opts) do
    kind = kind(args)
    timeout = Keyword.fetch!(opts, :timeout)

    with {:ok, dirs} <- dirs(dir),
         {:ok, others} <- others(args),
         {:ok, config} <- config([dirs | others], timeout),
         :ok <- allowed(args, config) do
      command(kind, dirs, args, config, timeout)
    end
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
  def kind([name | _]) when name in ~w(fetch ls-remote), do: :network

  def kind([name | _])
      when name in ~w(check-ref-format for-each-ref rev-list rev-parse show-ref status
                      symbolic-ref),
      do: :read

  def kind(args),
    do: raise(ArgumentError, "the server does not run git #{Enum.join(Enum.take(args, 2), " ")}")

  defp dirs(nil), do: {:ok, nil}

  defp dirs(dir) do
    case Dirs.find(dir) do
      {:ok, dirs} ->
        {:ok, dirs}

      {:error, :none} ->
        {:refused, "not a git repository: #{dir}"}

      {:error, reason} ->
        Logger.warning("Git was not run in #{dir}: #{reason}")
        {:refused, reason}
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
        {output, 0} -> {:cont, {:ok, found ++ settings(output)}}
        {_output, _status} -> {:halt, {:refused, "the git configuration could not be read"}}
        :timeout -> {:halt, :timeout}
      end
    end)
  end

  defp settings(output) do
    output
    |> String.split("\0", trim: true)
    |> Enum.chunk_every(2, 2, :discard)
    |> Enum.map(fn [scope, setting] ->
      # A name with no value at all means "true".
      case String.split(setting, "\n", parts: 2) do
        [key, value] -> {scope, key, value}
        [key] -> {scope, key, "true"}
      end
    end)
  end

  # `remotes.<name>` makes one name stand for several remotes, each of
  # which git fetches from in a command of its own, without the options
  # this one was given.
  defp allowed([name | _] = args, config) when name in ~w(fetch ls-remote) do
    groups = for {_scope, "remotes." <> group, _value} <- config, do: group

    if Enum.any?(groups, &(&1 in args)),
      do: {:refused, "the remote is a group of remotes, which the server does not fetch from"},
      else: :ok
  end

  defp allowed(_args, _config), do: :ok

  defp command(kind, dirs, args, config, timeout) do
    jail = Application.get_env(:joseph, :git_jail)
    args = harden(args)

    if kind in [:read, :write] and jail not in [nil, "", false] do
      jailed(jail, kind, dirs, args, config, timeout)
    else
      # A program is not started with a variable that is set and empty,
      # because a port takes that for one to remove, so `env` sets those.
      {empty, variables} = Enum.split_with(environment(dirs, config), &match?({_name, ""}, &1))

      Command.run(
        "env",
        for({name, ""} <- empty, do: name <> "=") ++ [git(), "-C", top(dirs) | args],
        stderr_to_stdout: true,
        env: variables,
        timeout: timeout
      )
    end
  end

  defp git, do: System.find_executable("git") || raise(ErlangError, original: :enoent)

  # The program at the other end of a remote on this machine is named by
  # the repository too, and so is the one that checks signatures.
  defp harden(["fetch" | rest]),
    do: ["fetch", "--upload-pack=git-upload-pack", "--no-recurse-submodules" | rest]

  defp harden(["ls-remote" | rest]), do: ["ls-remote", "--upload-pack=git-upload-pack" | rest]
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

    made = make_target(args)

    result =
      Command.run(
        jail,
        (~w(--unshare-all --clearenv --dev /dev --tmpfs /tmp --dir /var/empty) ++
           Enum.flat_map(~w(/nix/store /usr /bin /lib /lib64), &["--ro-bind-try", &1, &1]) ++
           binds(ignore_binds ++ folders(kind, dirs, args)) ++
           for({name, value} when is_binary(value) <- variables, do: ["--setenv", name, value]))
        |> List.flatten()
        |> Kernel.++(["--", git, "-C", top(dirs) | args]),
        stderr_to_stdout: true,
        cd: "/",
        timeout: timeout
      )

    # `rmdir` takes an empty folder only, so a checkout that is there stays.
    if made && not match?({_, 0}, result), do: File.rmdir(made)
    result
  end

  # `worktree add` is given an empty folder to fill, since the sandbox can
  # only be given a folder that exists.
  defp make_target(["worktree", "add" | rest]) do
    path = Dirs.real(target(rest))

    if not File.exists?(path) do
      File.mkdir_p!(path)
      path
    end
  end

  defp make_target(_args), do: nil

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
      for(path <- [dirs.git_dir, dirs.common_dir | write], path, do: {:write, Dirs.real(path)})
  end

  # `worktree list` says which worktrees have gone, so it has to see that
  # the others are there. Each is known by its `.git` file, which is all
  # that is shown of it.
  defp listed(["worktree", "list" | _], dirs) do
    for file <- Path.wildcard(Path.join(dirs.common_dir, "worktrees/*/gitdir")),
        {:ok, %File.Stat{type: :regular, size: size}} when size < 8_192 <- [File.lstat(file)],
        {:ok, text} <- [File.read(file)],
        path = text |> String.trim_trailing("\n") |> Path.expand(Path.dirname(file)),
        Path.basename(path) == ".git",
        match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)),
        do: {:read, path}
  end

  defp listed(_args, _dirs), do: []

  # The object folders of other repositories that this one borrows from
  # (`objects/info/alternates`), and those that they do.
  defp borrowed(dirs), do: borrowed([Path.join(dirs.common_dir, "objects")], [], 5)

  defp borrowed([], found, _depth), do: found
  defp borrowed(_objects, found, 0), do: found

  defp borrowed(objects, found, depth) do
    next =
      for folder <- objects,
          {:ok, text} <- [File.read(Path.join(folder, "info/alternates"))],
          line <- String.split(text, "\n", trim: true),
          not String.starts_with?(line, "#"),
          path = line |> Path.expand(folder) |> Dirs.real(),
          path not in found,
          Path.basename(path) == "objects",
          File.dir?(path) and File.exists?(Path.join(Path.dirname(path), "HEAD")),
          uniq: true,
          do: path

    borrowed(next, found ++ next, depth - 1)
  end

  # Outer folders first, since a later mount covers an earlier one. What
  # is in a folder that can be written to needs no mount of its own.
  defp binds(folders) do
    written = for {:write, path} <- folders, do: path

    folders
    |> Enum.reject(fn {mode, path} ->
      Enum.any?(written, &(within?(path, &1) and (mode == :read or path != &1)))
    end)
    |> Enum.uniq()
    |> Enum.sort_by(fn {_mode, path} -> byte_size(path) end)
    |> Enum.flat_map(fn
      {:read, path} -> ["--ro-bind", path, path]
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
