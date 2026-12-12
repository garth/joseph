defmodule Joseph.PrivateFile do
  @moduledoc """
  Writes a file that only its owner may read, in one step: a new file is
  made beside it, which nothing else can have opened, made `0600` before
  anything is written to it, and renamed over the file.

  The new file is created with `O_EXCL`, so a file or a link already at
  its name is never written through, and the rename replaces whatever is
  at the path, a link included, rather than following it. A reader sees
  the old file or the new one, never half of one.
  """

  @doc "Writes `data` to `path` as above. Returns `:ok` or `{:error, reason}`."
  def write(path, data) do
    temp = "#{path}.joseph-#{System.unique_integer([:positive])}"

    case File.open(temp, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        result =
          try do
            with :ok <- File.chmod(temp, 0o600), do: IO.binwrite(io, data)
          after
            File.close(io)
          end

        with :ok <- result, :ok <- File.rename(temp, path) do
          :ok
        else
          {:error, reason} ->
            File.rm(temp)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "As `write/2`, raising `File.Error` when it fails."
  def write!(path, data) do
    case write(path, data) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write to", path: path
    end
  end
end
