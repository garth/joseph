defmodule Joseph.MCP.TasksSocket do
  @moduledoc """
  The tasks' socket: the one MCP socket a task in the sandbox
  (`Joseph.Sandbox`) can reach.

  There is one only on a server that has a sandbox set up
  (`Joseph.Sandbox.command/0`). A server without one listens on its main
  socket alone, and makes no folder for this one.

  It is in a folder of its own, `tasks` beside the main socket
  (`beside/1`), because the folder is what a sandbox has mounted, and
  whatever is in the folder is in the sandbox too. So the folder is made
  sure of before the server listens (`prepare/1`): it is a real folder
  and not a link to one, it belongs to the server's user, and nobody else
  can open it.

  `path/0` is the socket a sandbox may be given. Its folder has been
  checked, and the server listens on it or is about to: `ready/1` checks
  the folder when the application starts, before any session's process
  does, and the listener checks it again before it listens. `path/0` is
  `nil` when the folder was refused or the socket could not be opened,
  and the listener has said why in the log (`explain/2`). A task that
  has to run in the sandbox does not start then
  (`Joseph.Sandbox.plan/3`).
  """

  alias Joseph.Failure

  @key {__MODULE__, :path}

  @doc "Where the tasks' socket of a server whose main socket is `socket` is."
  def beside(socket), do: Path.join([Path.dirname(socket), "tasks", "mcp.sock"])

  @doc "The tasks' socket a sandbox may be given, or `nil`."
  def path, do: :persistent_term.get(@key, nil)

  @doc """
  Checks the folder of the tasks' socket of a server whose main socket
  is `socket`, when the application starts and before any session's
  process does. The sessions' processes start beside the listener, and a
  task that is started again at boot must not be refused for a socket
  the listener is a moment from opening.

  It does nothing on a server with no sandbox or no main socket, and it
  says nothing of a folder it refuses: the listener meets the same fault
  and logs it.
  """
  def ready(nil), do: :ok

  def ready(socket) when is_binary(socket) do
    path = beside(socket)
    if Joseph.Sandbox.command() && prepare(path) == :ok, do: offer(path)
    :ok
  end

  @doc "Says that a sandbox may be given the socket at `path`."
  def offer(path) when is_binary(path), do: :persistent_term.put(@key, path)

  @doc "Says that no sandbox may be given the tasks' socket."
  def withdraw do
    :persistent_term.erase(@key)
    :ok
  end

  @doc """
  Makes the folder of the socket at `path` fit to mount in a sandbox:
  `:ok`, or `{:error, reason}` for `explain/2`.

  The folder is made if it is not there. One that is there must be a
  real folder: a link is refused, since a sandbox would get whatever the
  link points to. Its mode is set to 0700 whatever it was. Only a
  folder's owner may set its mode, so this also shows that the folder is
  the server's user's own.
  """
  def prepare(path) do
    folder = Path.dirname(path)

    with :ok <- File.mkdir_p(Path.dirname(folder)),
         :ok <- make(folder),
         {:ok, _stat} <- real(folder),
         :ok <- close(folder),
         # Read again, in case the folder was changed in between.
         {:ok, stat} <- real(folder) do
      if Bitwise.band(stat.mode, 0o777) == 0o700, do: :ok, else: {:error, :open_folder}
    end
  end

  defp make(folder) do
    case File.mkdir(folder) do
      {:error, :eexist} -> :ok
      other -> other
    end
  end

  # `lstat`, which says that a link is a link, where `stat` would answer
  # for the folder the link points to.
  defp real(folder) do
    case File.lstat(folder) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, stat}
      {:ok, %File.Stat{type: :symlink}} -> {:error, :folder_is_a_link}
      {:ok, _other} -> {:error, :not_a_folder}
      {:error, reason} -> {:error, reason}
    end
  end

  defp close(folder) do
    case File.chmod(folder, 0o700) do
      :ok -> :ok
      {:error, :eperm} -> {:error, :not_the_owner}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What the log says when the tasks' socket at `path` could not be opened
  for `reason`.
  """
  def explain(path, reason) do
    "The tasks' socket #{path} was not opened, because #{why(reason)}. " <>
      "No task can run in the sandbox until that is put right and the server is started again."
  end

  defp why(:folder_is_a_link),
    do: "its folder is a symbolic link, and it has to be a real folder"

  defp why(:not_a_folder), do: "what is at the path of its folder is not a folder"
  defp why(:not_the_owner), do: "its folder belongs to another user"
  defp why(:open_folder), do: "its folder could not be closed to other users"
  defp why(:socket_path_too_long), do: "the path is too long for a Unix socket"
  defp why(:in_use), do: "another server is listening on it"
  defp why(reason), do: "of an error (#{Failure.name(reason)})"
end
