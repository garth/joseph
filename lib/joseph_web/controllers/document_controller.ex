defmodule JosephWeb.DocumentController do
  @moduledoc """
  Renders a Markdown document from a session's files area (`Joseph.Files`)
  for the document viewer (`JosephWeb.JosephComponents.markdown_viewer/1`),
  to logged-in browsers only.

  `/documents/<session id>/<path>` reaches the same files as
  `/files/<session id>/<path>`, through the same checks
  (`Joseph.Files.open/2`), and answers in JSON: the file's name, the
  text of its first heading as `title`, its addresses as `raw` and
  `download`, its size, and `html`, the document rendered by
  `JosephWeb.Markdown.document/2`. That renderer lets through a fixed set
  of elements and no attributes from the text, so the viewer may put the
  HTML into the page.

  A file that is not Markdown, or is missing, is a 404. One over the size
  limit (`config :joseph, :documents, max_bytes:`, a megabyte) is a 413,
  and so is one whose HTML would be over `max_html_bytes` (four megabytes)
  or whose render takes longer than `render_timeout` (five seconds), with
  `rendered: true` in the answer. One that is not UTF-8 text, or that
  holds a NUL, is a 422. Each still gives the addresses, so the viewer can
  offer the file as it is.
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
         {:ok, file} <- Files.open(session_id, segments) do
      try do
        # The session ID is the one `Files.open/2` took, which is written
        # as the server writes one.
        address = Files.route(session_id, Path.join(segments))
        about = %{name: file.name, raw: address, download: address <> "?download=1"}
        respond(conn, file, address, about, max_bytes())
      after
        Files.close(file)
      end
    else
      _ -> not_found(conn)
    end
  end

  # The text is read from the handle `Files.open/2` checked, and never more
  # of it than the limit and one byte, so a file that grows after the check
  # is refused all the same.
  defp respond(conn, %{size: size}, _address, about, limit) when size > limit,
    do: too_large(conn, about, size, limit)

  defp respond(conn, file, address, about, limit) do
    case Files.read(file, limit) do
      {:ok, text} ->
        about = Map.put(about, :size, byte_size(text))

        with true <- text?(text),
             {:ok, %{html: html, title: title}} <-
               Markdown.document(text, address, max_bytes: max_html(), timeout: render_timeout()) do
          json(conn, Map.merge(about, %{html: html, title: title}))
        else
          false ->
            conn |> put_status(422) |> json(Map.put(about, :error, "not_text"))

          # A short text can still render into more than the viewer should
          # take: a reference link may be used any number of times.
          {:error, :too_large} ->
            conn
            |> put_status(413)
            |> json(Map.merge(about, %{error: "too_large", rendered: true}))
        end

      {:error, :too_large} ->
        too_large(conn, about, limit + 1, limit)

      {:error, _reason} ->
        not_found(conn)
    end
  end

  # UTF-8 with no NUL in it. UTF-16 with no byte order mark is often valid
  # UTF-8 too, a NUL beside each ASCII letter, and so is much binary.
  defp text?(text), do: String.valid?(text) and not String.contains?(text, <<0>>)

  defp too_large(conn, about, size, limit) do
    conn
    |> put_status(413)
    |> json(Map.merge(about, %{error: "too_large", size: size, limit: limit}))
  end

  defp not_found(conn), do: conn |> put_status(:not_found) |> json(%{error: "not_found"})

  defp max_bytes, do: Application.get_env(:joseph, :documents, [])[:max_bytes] || 1024 * 1024

  defp max_html,
    do: Application.get_env(:joseph, :documents, [])[:max_html_bytes] || 4 * 1024 * 1024

  defp render_timeout,
    do: Application.get_env(:joseph, :documents, [])[:render_timeout] || 5_000
end
