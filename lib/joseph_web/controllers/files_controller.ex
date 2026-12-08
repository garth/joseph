defmodule JosephWeb.FilesController do
  @moduledoc """
  Serves what a session's agent has put in its files area
  (`Joseph.Files`), to logged-in browsers only.

  An agent writes these files, and it may have been led astray by
  something it read. They are served from the same address as the app, so
  each response is sandboxed: the browser treats the file as coming from
  nowhere, and a page among them cannot use the user's login, read the
  app's pages or act in it. Scripts inside such a page still run, so a
  report can draw its charts.

  A request may ask for part of a file with a `Range` header, which is
  how a browser moves about in a video.
  """

  use JosephWeb, :controller

  alias Joseph.Files

  def show(conn, %{"session_id" => session_id, "path" => segments} = params) do
    with {:ok, path} <- Files.resolve(session_id, segments),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      conn =
        conn
        |> as_download(path, params["download"])
        |> put_resp_content_type(MIME.from_path(path), nil)
        |> put_resp_header("content-security-policy", "sandbox allow-scripts allow-popups")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("cache-control", "private, no-cache")
        |> put_resp_header("accept-ranges", "bytes")

      case range(get_req_header(conn, "range"), size) do
        :whole ->
          send_file(conn, 200, path)

        {first, last} ->
          conn
          |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
          |> send_file(206, path, first, last - first + 1)

        :unsatisfiable ->
          conn
          |> put_resp_header("content-range", "bytes */#{size}")
          |> send_resp(416, "")
      end
    else
      _ -> conn |> put_status(:not_found) |> text("There is no such file.")
    end
  end

  # The part of a file of `size` bytes that a Range header asks for. Only
  # a single range is honoured; anything else gets the whole file.
  defp range(["bytes=" <> spec], size) do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, String.trim(spec)) do
      [_, "", ""] ->
        :whole

      # The last so many bytes.
      [_, "", count] ->
        count = String.to_integer(count)
        if count == 0 or size == 0, do: :unsatisfiable, else: {max(size - count, 0), size - 1}

      [_, first, last] ->
        first = String.to_integer(first)
        last = if last == "", do: size - 1, else: min(String.to_integer(last), size - 1)
        if first >= size or first > last, do: :unsatisfiable, else: {first, last}

      nil ->
        :whole
    end
  end

  defp range(_header, _size), do: :whole

  # `?download=1` makes the browser save the file in place of showing it.
  defp as_download(conn, _path, nil), do: conn

  defp as_download(conn, path, _download) do
    name = path |> Path.basename() |> String.replace(~r/[^\w.\- ]/u, "_")
    put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{name}"))
  end
end
