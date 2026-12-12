defmodule Joseph.Files do
  @moduledoc """
  A session's files area: a folder where its agent puts what the user
  should be able to open, such as an image, a report or a page. The web
  app serves the folder at `/files/<session id>/` to logged-in browsers.

  The folder is in the files location (`Joseph.Paths.get(:files)`), apart
  from the session's workspace, so nothing is published by accident. The
  agent finds it in `JOSEPH_FILES_DIR` and its address in
  `JOSEPH_FILES_URL`. It outlives the session: an archived task's files can
  still be opened, and still appear where the conversation shows them,
  until the user deletes them from the session's page.
  """

  alias Joseph.Paths

  @doc "The session's folder, created if it does not exist."
  def dir(session_id), do: Paths.session_dir(:files, session_id)

  @doc "The address of the session's folder, or of the file at `path` in it."
  def url(session_id, path \\ nil) do
    base = JosephWeb.Endpoint.url() <> "/files/" <> session_id
    if path, do: base <> "/" <> encode(path), else: base
  end

  @doc """
  The path of the file at `path` in the session's folder on this server,
  with no scheme or host (`/files/<session id>/<path>`), encoded as in a
  link.
  """
  def route(session_id, path), do: "/files/" <> session_id <> "/" <> encode(path)

  @doc """
  The files in the session's folder, as `%{path: path, size: bytes,
  modified: time}` with `path` relative to the folder, in order of path.
  Links are left out, since they are not served.
  """
  def list(session_id) do
    root = Path.join(Paths.get(:files), session_id)
    root |> walk("") |> Enum.sort_by(& &1.path)
  end

  defp walk(root, relative) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(relative, name)

          case File.lstat(Path.join(root, path), time: :posix) do
            {:ok, %File.Stat{type: :regular} = stat} ->
              [%{path: path, size: stat.size, modified: DateTime.from_unix!(stat.mtime)}]

            {:ok, %File.Stat{type: :directory}} ->
              walk(root, path)

            _ ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  end

  @doc """
  The file a request for `segments` under the session's folder may be
  given: `{:ok, absolute_path}` or `:error`.

  Only a regular file inside the folder is served. A path that climbs out
  with `..`, or that passes through a link, is refused: an agent could
  otherwise publish any file the server's user can read by linking to it.
  """
  def resolve(session_id, segments) when is_list(segments) and segments != [] do
    root = Path.join(Paths.get(:files), session_id)

    with {:ok, _} <- Ecto.UUID.cast(session_id),
         true <- Enum.all?(segments, &safe_segment?/1),
         :ok <- no_links(root, segments),
         path = Path.join([root | segments]),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
      {:ok, path}
    else
      _ -> :error
    end
  end

  def resolve(_session_id, _segments), do: :error

  defp safe_segment?(segment) do
    segment not in ["", ".", ".."] and not String.contains?(segment, ["/", "\\", <<0>>])
  end

  # Every folder on the way down has to be a real folder.
  defp no_links(root, segments) do
    segments
    |> Enum.drop(-1)
    |> Enum.reduce_while(root, fn segment, dir ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, next}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      _dir -> :ok
    end
  end

  @doc "Removes the session's folder and what is in it."
  def remove(session_id) do
    File.rm_rf(Path.join(Paths.get(:files), session_id))
    :ok
  end

  defp encode(path) do
    path
    |> Path.split()
    |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)
  end
end
