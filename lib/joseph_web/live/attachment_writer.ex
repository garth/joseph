defmodule JosephWeb.AttachmentWriter do
  @moduledoc """
  Where LiveView writes a file that is being attached, until its message
  is sent.

  LiveView's own writer puts an upload in the system's temporary
  directory, in a file that every user of the machine can read. This one
  writes it under the uploads location (`Joseph.Attachments.staging_dir/0`),
  in a directory with mode 0700 and a file with mode 0600, so only the
  server's user can read what has arrived.

  The file goes when the upload's process does: once the message has been
  sent and the file stored, when the user takes the file off again, when
  an upload fails, and when the page that held it is closed.
  """

  @behaviour Phoenix.LiveView.UploadWriter

  alias Joseph.Attachments

  @impl true
  def init(_opts) do
    path = Path.join(Attachments.staging_dir(), Ecto.UUID.generate())

    with :ok <- Attachments.prepare_staging(),
         {:ok, file} <- File.open(path, [:binary, :write, :exclusive]),
         # Nothing has been written yet.
         :ok <- File.chmod(path, 0o600) do
      remove_with(self(), path)
      {:ok, %{path: path, file: file}}
    end
  end

  @impl true
  def meta(state), do: %{path: state.path}

  @impl true
  def write_chunk(data, state) do
    # A full disk, say, fails the upload and does not bring the page down.
    case :file.write(state.file, data) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  @impl true
  def close(state, _reason) do
    case File.close(state.file) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason}
    end
  end

  # The upload's process ends when the file has been taken, cancelled or
  # abandoned. Whatever is still at `path` then is of no more use.
  defp remove_with(owner, path) do
    spawn(fn ->
      ref = Process.monitor(owner)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> File.rm(path)
      end
    end)
  end
end
