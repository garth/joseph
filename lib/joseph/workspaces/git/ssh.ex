defmodule Joseph.Workspaces.Git.Ssh do
  @moduledoc """
  What the server's git needs to know about SSH before it talks to a
  remote: which configuration files SSH reads, and whether its
  configuration limits how long a connection may take.

  ## Why the files matter

  OpenSSH refuses an included configuration file, and `~/.ssh/config`,
  unless root or the user it runs as owns it and nobody else can write to
  it. The sandbox `Joseph.Workspaces.Git.Call` runs a fetch in is a user
  namespace, which without privileges can map one user only, the
  server's. In it root's files seem to belong to nobody, so SSH refuses
  every one that is included: on NixOS the file systemd adds to
  `/etc/ssh/ssh_config`, and a `~/.ssh/config` that is a link into the Nix
  store.

  So SSH is asked first, outside the sandbox, which files it reads
  (`ssh -G -v`, which connects to nothing). Each one that belongs to root
  is checked as OpenSSH checks it, and the sandbox gets its contents
  mounted at the file's own path, as a file of the server's user that
  cannot be written to. SSH then reads the configuration it would have
  read, at the same paths and in the same order, with its own checks on,
  host keys included.

  A file that fails the check is left as it is, so SSH refuses it in the
  sandbox as it does outside. A command that is not OpenSSH, or that does
  not answer in time, gives no files, and git runs without any.
  """

  import Bitwise

  require Logger

  alias Joseph.Command
  alias Joseph.Workspaces.Git.Dirs

  @probe_timeout 5_000

  @type found :: %{files: [String.t()], connect_timeout?: boolean()}

  @doc """
  Asks the SSH `command`, a line for the shell as git takes it, what it
  would read to reach `url`, an address `Joseph.Workspaces.Git.Hosts`
  wrote out. `variables` is the environment git will have.

  `:files` are the real paths of the files that belong to root and pass
  OpenSSH's check. `:connect_timeout?` says that the configuration was
  read and has no `ConnectTimeout`, so that the caller may give one.
  """
  @spec look(String.t(), String.t(), [{String.t(), String.t() | nil}]) :: found()
  def look(command, url, variables) do
    case destination(url) do
      nil -> %{files: [], connect_timeout?: false}
      args -> command |> ask(args, variables) |> found()
    end
  end

  # The port and the destination as git gives them to SSH.
  defp destination(url) do
    case Regex.run(~r{\A(?:ssh://([^/:]+)(?::(\d+))?/|([^/:]+):)}, url) do
      [_, host] -> [host]
      [_, host, port] -> ["-p", port, host]
      [_, "", "", host] -> [host]
      nil -> nil
    end
  end

  defp ask(command, args, variables) do
    # Git starts SSH with a shell in the same way.
    case Command.run("sh", ["-c", command <> ~s( "$@"), "ssh", "-G", "-v" | args],
           cd: "/",
           env: variables,
           timeout: @probe_timeout,
           kill_after: 1_000,
           max_output: 1_000_000,
           stderr_to_stdout: true
         ) do
      {output, _status} ->
        String.split(output, ~r/\r?\n/)

      :timeout ->
        Logger.warning("SSH did not say in time which configuration files it reads")
        []
    end
  end

  defp found(lines) do
    files =
      for "debug1: Reading configuration data /" <> path <- lines,
          file = Dirs.real("/" <> path),
          sound?(file),
          uniq: true,
          do: file

    %{files: files, connect_timeout?: "connecttimeout none" in lines}
  end

  @doc """
  Whether `path`, a real path, is a file of root's that OpenSSH takes for
  its configuration: a regular file only root can write to. OpenSSH looks
  at the file it has opened, and this looks before it is opened, so each
  folder above has to be one in which only root and the server's user can
  put another file in its place. OpenSSH trusts those two anyway.
  """
  @spec sound?(String.t()) :: boolean()
  def sound?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, uid: 0, mode: mode}} when (mode &&& 0o022) == 0 ->
        path |> Path.dirname() |> kept?(own_uid())

      _ ->
        false
    end
  end

  defp kept?(dir, own) do
    case File.lstat(dir) do
      # In a folder with the sticky bit, as the Nix store has, nobody but
      # its owner and root can replace a file of root's.
      {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}}
      when uid in [0, own] and ((mode &&& 0o022) == 0 or (mode &&& 0o1000) != 0) ->
        dir == "/" or kept?(Path.dirname(dir), own)

      _ ->
        false
    end
  end

  # The user the server runs as, or root when that cannot be read, which
  # leaves only root's folders.
  defp own_uid do
    case File.stat("/proc/self") do
      {:ok, %File.Stat{uid: uid}} -> uid
      {:error, _} -> 0
    end
  end
end
