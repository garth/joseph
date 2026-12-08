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
  """

  use JosephWeb, :controller

  alias Joseph.Files

  def show(conn, %{"session_id" => session_id, "path" => segments} = params) do
    case Files.resolve(session_id, segments) do
      {:ok, path} ->
        conn
        |> as_download(path, params["download"])
        |> put_resp_content_type(MIME.from_path(path), nil)
        |> put_resp_header("content-security-policy", "sandbox allow-scripts allow-popups")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("cache-control", "private, no-cache")
        |> send_file(200, path)

      :error ->
        conn |> put_status(:not_found) |> text("There is no such file.")
    end
  end

  # `?download=1` makes the browser save the file in place of showing it.
  defp as_download(conn, _path, nil), do: conn

  defp as_download(conn, path, _download) do
    name = path |> Path.basename() |> String.replace(~r/[^\w.\- ]/u, "_")
    put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{name}"))
  end
end
