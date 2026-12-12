defmodule JosephWeb.DocumentController do
  @moduledoc """
  Renders a Markdown document from a session's files area (`Joseph.Files`)
  for the document viewer (`JosephWeb.JosephComponents.markdown_viewer/1`),
  to logged-in browsers only.

  `/documents/<session id>/<path>` reaches the same files as
  `/files/<session id>/<path>`, through the same checks
  (`Joseph.Files.resolve/2`), and answers in JSON: the file's name, the
  text of its first heading as `title`, its addresses as `raw` and
  `download`, its size, and `html`, the document rendered by
  `JosephWeb.Markdown.document/2`. That renderer lets through a fixed set
  of elements and no attributes from the text, so the viewer may put the
  HTML into the page.

  A file that is not Markdown, or is missing, is a 404. One over the size
  limit (`config :joseph, :documents, max_bytes:`, a megabyte) is a 413,
  and one that is not UTF-8 text a 422; each still gives the addresses, so
  the viewer can offer the file as it is.
  """

  use JosephWeb, :controller

  alias Joseph.Files
  alias JosephWeb.Markdown

  def show(conn, %{"session_id" => session_id, "path" => segments}) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-cache")
      |> put_resp_header("x-content-type-options", "nosniff")

    with true <- Markdown.document?(List.last(segments) || ""),
         {:ok, path} <- Files.resolve(session_id, segments),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      address = Files.route(session_id, Path.join(segments))
      about = %{name: List.last(segments), raw: address, download: address <> "?download=1"}
      limit = max_bytes()

      cond do
        size > limit ->
          conn
          |> put_status(413)
          |> json(Map.merge(about, %{error: "too_large", size: size, limit: limit}))

        true ->
          render_document(conn, path, address, Map.put(about, :size, size))
      end
    else
      _ -> conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  defp render_document(conn, path, address, about) do
    with {:ok, text} <- File.read(path),
         true <- String.valid?(text) do
      %{html: html, title: title} = Markdown.document(text, address)
      json(conn, Map.merge(about, %{html: html, title: title}))
    else
      false -> conn |> put_status(422) |> json(Map.put(about, :error, "not_text"))
      _error -> conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  defp max_bytes, do: Application.get_env(:joseph, :documents, [])[:max_bytes] || 1024 * 1024
end
