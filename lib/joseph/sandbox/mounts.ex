defmodule Joseph.Sandbox.Mounts do
  @moduledoc """
  The options that tell bubblewrap what a sandboxed task can see
  (`Joseph.Sandbox`). Nothing is there unless it is named here.

  `list/1` and `args/2` take what belongs to the task:

    * `:home`, the task's own home folder, which goes where the server's
      user has theirs, so that every program finds its settings in the
      place it expects and finds only the task's own
    * `:tmp`, the task's own temporary folder, which goes at `/tmp`
    * `:write`, the folders the task may change
    * `:read`, the folders and files it may only read
    * `:write_at` and `:read_at`, the same as `{from, to}` pairs, for a
      folder or file that is mounted at another path than its own: the
      task's view of the attachments, and a folder of the policy's, which
      is taken from where it really is and put at the path the policy
      names
    * `:links`, as `{target, at}`: links made in the task's view, such as
      one from where a program looks for its sign-in to the file in the
      folder that holds it. Bubblewrap makes the link itself, inside the
      view, so the server writes nothing into a folder the task can write
      to. A link that is there already and names the same file is left;
      anything else at its place stops the launch
    * `:cwd`, where its agent starts

  and adds what every task gets from the system, read-only: the Nix
  store, `/bin` and `/usr` where they exist, and the entries of `/etc` in
  `@etc`. An entry of `/etc` that is a link into the Nix store, as most
  are on NixOS, is made again as a link, so that it stays right when the
  system is rebuilt while the task runs; any other is mounted as the file
  or folder it is now. `/run` is empty apart from `/run/current-system`,
  `/proc` shows the task's own processes and `/dev` is a small one of its
  own.

  The root that all of this is mounted in is made read-only at the end, so
  a task cannot add a file to `/etc` that a program would take for the
  machine's own settings, such as Claude Code's managed ones. That holds for
  the root alone: each folder mounted in it is as it was mounted.

  Every other path is mounted where it is outside, so a path in a brief,
  a log or an error means the same inside. What the task writes to is mounted
  as a folder and never as a single file in it that a program replaces by
  renaming, since the mount would go on showing the old file. A single
  file it only reads, such as the user's settings, shows what the file
  held when the agent started.

  The folders are sorted so that one inside another comes after it, and
  a folder the task may write to that lies inside a read-only one stays
  writable.
  """

  # Each task has its own process IDs, System V IPC, host name and
  # control groups. The network is the machine's own in this phase.
  @namespaces ~w(--die-with-parent --unshare-user --unshare-pid --unshare-ipc --unshare-uts
                 --unshare-cgroup)

  @system ~w(/nix/store /bin /usr /lib /lib64)

  # What programs read in /etc to find users, hosts, certificates, time
  # zones, shells' and tools' settings. Nothing here is a secret.
  @etc ~w(passwd group nsswitch.conf resolv.conf hosts hostname localtime zoneinfo ssl pki
          ca-certificates nix os-release profile bashrc zshrc zshenv zprofile zinputrc inputrc
          terminfo fonts mime.types services protocols shells login.defs gitconfig ld.so.cache
          ld.so.conf ld.so.conf.d alternatives set-environment profiles static claude-code)

  @doc "The namespaces a sandbox has of its own, as bubblewrap's options."
  def namespaces, do: @namespaces

  @typedoc """
  One thing put in the view, as `{mode, from, to}`: `from` outside is at
  `to` inside, to read or to write. `:read_try` is `:read` for what may not
  exist, and `:link` is a link at `to` that names `from`, which mounts
  nothing.
  """
  @type mount :: {:read | :read_try | :write | :link, from :: String.t(), to :: String.t()}

  @doc """
  All that is put in a task's view, in the order bubblewrap does it. The
  options are made from this list (`args/2`), and it is what
  `Joseph.Sandbox` checks for sign-ins, so nothing can be mounted that the
  check has not seen.
  """
  @spec list(map()) :: [mount()]
  def list(%{home: {home, at}, tmp: tmp} = spec) do
    folders =
      [{:write, home, at}, {:write, tmp, "/tmp"}] ++
        for(path <- Map.get(spec, :write, []), do: {:write, path, path}) ++
        for({from, to} <- Map.get(spec, :write_at, []), do: {:write, from, to}) ++
        for(path <- Map.get(spec, :read, []), do: {:read, path, path}) ++
        for({from, to} <- Map.get(spec, :read_at, []), do: {:read, from, to})

    for(path <- @system, do: {:read_try, path, path}) ++
      etc() ++
      current_system() ++
      sorted(folders) ++
      for({target, at} <- Map.get(spec, :links, []), do: {:link, target, at})
  end

  @doc "Bubblewrap's options for a task, as above, with the mounts in `mounts` (`list/1`)."
  def args(%{cwd: cwd} = spec, mounts \\ nil) do
    @namespaces ++
      ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/run"] ++
      Enum.flat_map(mounts || list(spec), fn {mode, from, to} -> [option(mode), from, to] end) ++
      ["--remount-ro", "/", "--chdir", cwd]
  end

  defp option(:read), do: "--ro-bind"
  defp option(:read_try), do: "--ro-bind-try"
  defp option(:write), do: "--bind"
  defp option(:link), do: "--symlink"

  # A folder inside another is mounted after it, or it would be hidden.
  # Sorting by the number of parts does that, and the sort is stable, so
  # of two entries for one place the later one counts: `:write` is put
  # last.
  defp sorted(folders) do
    folders
    |> Enum.uniq()
    |> Enum.sort_by(fn {mode, _from, to} -> {length(Path.split(to)), mode == :write} end)
  end

  defp etc do
    Enum.flat_map(@etc, fn name ->
      path = Path.join("/etc", name)
      real = Joseph.Workspaces.Git.Dirs.real(path)

      cond do
        not File.exists?(real) -> []
        String.starts_with?(real, "/nix/store/") -> [{:link, real, path}]
        true -> [{:read, real, path}]
      end
    end)
  end

  # NixOS keeps the running system's programs behind this link, and PATH
  # names it.
  defp current_system do
    case File.read_link("/run/current-system") do
      {:ok, "/nix/store/" <> _ = target} -> [{:link, target, "/run/current-system"}]
      _ -> []
    end
  end
end
