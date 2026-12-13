defmodule JosephWeb.WidgetImageController do
  @moduledoc """
  Serves the pictures that widgets hold (`Joseph.Widgets.Images`), to
  logged-in browsers only, at `/widgets/<id>/images/<name>`.

  Only an image the widget's `data.json` describes is served, read from a
  handle that `Joseph.VerifiedFile` checked (never through a link or a
  second name, and never more than the bytes described), and only when
  its bytes have the SHA-256 that `data.json` holds; its type is told
  again from them, so a file put in the folder by hand, or changed there,
  is not sent as something else. The browser is told not to guess another
  type, and the response is sandboxed with no sources allowed, in case a
  browser opens it as a page.

  The SHA-256 is the ETag, and the browser may keep a copy but must ask
  again each time it shows it (`no-cache`), so a copy kept in the cache
  is not shown once the device has logged out. A request whose
  `If-None-Match` names the ETag, weakly or among others, or is `*`, is
  answered 304 without reading the image.

  The route takes any `Accept` header (the `:browser_media` pipeline),
  since a browser asking for a picture names image types.
  """

  use JosephWeb, :controller

  alias Joseph.Widgets

  def show(conn, %{"id" => id, "name" => name}) do
    case Widgets.image_meta(id, name) do
      {:ok, meta} -> serve(conn, id, name, meta)
      :error -> not_found(conn)
    end
  end

  defp serve(conn, id, name, meta) do
    etag = ~s("#{meta["sha256"]}")

    if fresh?(conn, etag) do
      conn |> headers(meta, etag) |> send_resp(304, "")
    else
      case Widgets.image_bytes(id, name, meta) do
        {:ok, bytes} -> conn |> headers(meta, etag) |> send_resp(200, bytes)
        :error -> not_found(conn)
      end
    end
  end

  defp not_found(conn), do: conn |> put_status(:not_found) |> text("There is no such image.")

  defp headers(conn, meta, etag) do
    conn
    |> put_resp_content_type(meta["type"], nil)
    |> put_resp_header("content-disposition", "inline")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
    |> put_resp_header("cache-control", "private, no-cache")
    |> put_resp_header("etag", etag)
  end

  # Whether `If-None-Match` names `etag`: a list of entity tags, compared
  # weakly (a `W/` before one is ignored), or `*`.
  defp fresh?(conn, etag) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.any?(fn tag -> tag == "*" or String.replace_prefix(tag, "W/", "") == etag end)
  end
end
