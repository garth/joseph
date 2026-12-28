defmodule Joseph.Sandbox.Grants do
  @moduledoc """
  The folders each sandboxed task was given to write to, kept from the
  launch for as long as its agent may still have them.

  A mount stays as it was made. When the policy stops giving a folder
  away, a task that is running goes on writing to it, and could change
  where a name in it leads just before another task's launch follows that
  name. So `Joseph.Sandbox` judges a path by the folders the policy gives
  now and by these as well.

  They are in the file `written` in the session's folder under the
  sandboxes, beside its home, where no task can reach. `record/2` adds to
  what earlier launches of the session were given. They count until the
  session is archived and its terminal has gone, and the file goes with
  the sandbox (`Joseph.Sandbox.remove/1`).
  """

  alias Joseph.{Paths, PrivateFile, Sessions}
  alias Joseph.Harness.Tmux
  alias Joseph.Sessions.Session

  @name "written"

  @doc """
  Runs `fun` while no other launch reads the policy, judges its folders
  or records them, so that a launch sees either the policy another one
  went by or what that one recorded.
  """
  def locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  @doc """
  Adds `folders`, by where they really are, to what the session
  `session_id` was given to write to: `:ok` or `{:error, reason}`. The
  session's folder has to be there.
  """
  def record(_session_id, []), do: :ok

  def record(session_id, folders) do
    with {:ok, before} <- read(session_id) do
      case Enum.uniq(before ++ folders) do
        ^before -> :ok
        all -> PrivateFile.write(file(session_id), Jason.encode!(all))
      end
    end
  end

  @doc """
  Every folder that a task whose agent may still run was given to write
  to: `{:ok, folders}`, or `{:error, reason}` when one of the files could
  not be read.
  """
  def held do
    case File.ls(Paths.get(:sandboxes)) do
      {:ok, ids} -> Enum.reduce_while(ids, {:ok, []}, &add/2)
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp add(id, {:ok, found}) do
    case read(id) do
      {:ok, []} -> {:cont, {:ok, found}}
      {:ok, folders} -> {:cont, {:ok, if(running?(id), do: folders ++ found, else: found)}}
      error -> {:halt, error}
    end
  end

  # The agent of a session that is not archived may be started again at
  # any time, and one that is archived may take a moment to end.
  defp running?(id) do
    case Sessions.get_session(id) do
      %Session{archived_at: %DateTime{}} = session -> Tmux.presence(session) != :gone
      _ -> true
    end
  end

  defp read(id) do
    with {:ok, text} <- File.read(file(id)),
         {:ok, [_ | _] = folders} <- Jason.decode(text),
         true <- Enum.all?(folders, &is_binary/1) do
      {:ok, folders}
    else
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, []}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :unreadable}
    end
  end

  defp file(id), do: Path.join([Paths.get(:sandboxes), id, @name])
end
