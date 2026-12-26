defmodule JosephWeb.UploadsController do
  @moduledoc """
  Serves the files the user attached to messages (`Joseph.Attachments`), to
  logged-in browsers only.

  The files come from outside, so none of them is trusted with the app's
  address. The type sent is the one the server found when it stored the
  file, and the browser is told not to guess another. A PNG, JPEG, GIF,
  WebP or AVIF picture is shown as it is. Everything else is a download:
  a page, a script or an SVG among the attachments is never opened as a
  document of this site. An SVG keeps its type, so that an `img` element
  can show it, which runs nothing in it. Each response is sandboxed as
  well, in case a browser shows one all the same.

  A file that is on its way when its device is logged out stops there
  (`JosephWeb.SendFile`).
  """

  use JosephWeb, :controller

  alias Joseph.Attachments
  alias JosephWeb.SendFile

  def show(conn, %{"id" => id, "name" => name} = params) do
    with {:ok, attachment, path} <- Attachments.resolve(id, name),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        serve(conn, attachment, file, params)
      after
        :file.close(file)
      end
    else
      _none -> conn |> put_status(:not_found) |> text("There is no such file.")
    end
  end

  defp serve(conn, attachment, file, params) do
    etag = ~s("#{attachment.id}")
    inline? = Attachments.inline?(attachment.content_type) and params["download"] == nil

    conn =
      conn
      |> put_resp_content_type(served_type(attachment.content_type), nil)
      |> put_resp_header("content-disposition", disposition(inline?, attachment))
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
      |> put_resp_header("cross-origin-resource-policy", "same-origin")
      # A file never changes under its id, so the browser may keep it,
      # but it asks each time, which is when the login is checked.
      |> put_resp_header("cache-control", "private, no-cache")
      |> put_resp_header("etag", etag)

    if etag in get_req_header(conn, "if-none-match") do
      send_resp(conn, 304, "")
    else
      {:ok, size} = :file.position(file, :eof)

      SendFile.send_part(
        conn,
        200,
        attachment.stored_name,
        0,
        size,
        &:file.pread(file, &1, &2)
      )
    end
  end

  # A picture goes out as what it is. Nothing else is given a type a
  # browser would open.
  defp served_type(type) do
    if Attachments.image?(type), do: type, else: "application/octet-stream"
  end

  defp disposition(true, _attachment), do: "inline"

  # The plain name is the one the server made. The name the file came with
  # follows, encoded, for browsers that read it.
  defp disposition(false, attachment) do
    encoded = URI.encode(attachment.name, &URI.char_unreserved?/1)
    ~s(attachment; filename="#{attachment.stored_name}"; filename*=UTF-8''#{encoded})
  end
end
