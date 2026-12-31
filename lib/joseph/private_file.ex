defmodule Joseph.PrivateFile do
  @moduledoc """
  Writes a file that only its owner may read, in one step, and renames it
  over the file.

  Erlang cannot give a new file a mode as it creates it, so a file it
  makes starts with whatever the process's umask allows (0644 under the
  usual 022) until it is changed, and another user could open it in that
  moment and read what is written later. So the new file is made inside a
  folder of its own beside the path, which is made first and closed to
  everyone but the owner (0700) while it is still empty: nobody else can
  reach a name inside it. The file is made there with `O_EXCL`, made
  `0600`, written, and renamed out over the path, and the folder removed.

  The rename replaces whatever is at the path, a link included, rather
  than following it. A reader sees the old file or the new one, never
  half of one.
  """

  @doc """
  Writes `data` to `path` as above. Returns `:ok` or `{:error, reason}`.

  With `before_rename:`, a function called once the new file is written
  and just before it replaces the path: unless it returns `:ok`, nothing
  is replaced and what it returned comes back (a writer that must not
  overwrite a change made by someone else checks for one there).

  With `temp_in:`, the new file is made in a folder there and not beside the
  path. It is for a path in a folder that somebody else can write to, such
  as a sandboxed task's home: a name made beside it could be changed for a
  link before the file is opened, and what is written would go where the
  link leads. The folder has to be on the same file system as the path.
  """
  def write(path, data, opts \\ []) do
    beside = Path.join(Keyword.get(opts, :temp_in, Path.dirname(path)), Path.basename(path))
    folder = "#{beside}.joseph-#{System.unique_integer([:positive])}"
    temp = Path.join(folder, "new")
    check = Keyword.get(opts, :before_rename, fn -> :ok end)

    case File.mkdir(folder) do
      :ok ->
        try do
          with :ok <- File.chmod(folder, 0o700),
               :ok <- write_new(temp, data),
               :ok <- check.() do
            File.rename(temp, path)
          end
        after
          File.rm(temp)
          File.rmdir(folder)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_new(temp, data) do
    case File.open(temp, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        try do
          with :ok <- File.chmod(temp, 0o600), do: IO.binwrite(io, data)
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "As `write/3`, raising `File.Error` when it fails."
  def write!(path, data, opts \\ []) do
    case write(path, data, opts) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write to", path: path
    end
  end
end
