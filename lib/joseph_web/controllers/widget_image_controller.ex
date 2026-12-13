defmodule JosephWeb.WidgetImageController do
  @moduledoc """
  Serves the pictures that widgets hold (`Joseph.Widgets.Images`), to
  logged-in browsers only, at `/widgets/<id>/images/<name>`.

  Only an image the widget's `data.json` describes is served, read without
  following a link, and its type is told again from its bytes, so a file
  put in the folder by hand, or changed there, is not sent as something
  else. The browser is told not to guess another type, and the response is
  sandboxed with no sources allowed, in case a browser opens it as a page.

  The address a card draws carries `?v=` and the start of the image's
  SHA-256 (`Images.version/1`). A request whose `v` matches the image as
  it is now may be kept by the browser for a week without asking again,
  since a changed image has another address; any other is checked each
  time against its ETag.
  """

  use JosephWeb, :controller

  alias Joseph.Widgets
  alias Joseph.Widgets.Images

  def show(conn, %{"id" => id, "name" => name} = params) do
    case Widgets.image(id, name) do
      {:ok, bytes, meta} ->
        etag = ~s("#{meta["sha256"]}")

        cache =
          if params["v"] != nil and params["v"] == Images.version(meta),
            do: "private, max-age=604800, immutable",
            else: "private, no-cache"

        conn =
          conn
          |> put_resp_content_type(meta["type"], nil)
          |> put_resp_header("content-disposition", "inline")
          |> put_resp_header("x-content-type-options", "nosniff")
          |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
          |> put_resp_header("cross-origin-resource-policy", "same-origin")
          |> put_resp_header("cache-control", cache)
          |> put_resp_header("etag", etag)

        if etag in get_req_header(conn, "if-none-match"),
          do: send_resp(conn, 304, ""),
          else: send_resp(conn, 200, bytes)

      :error ->
        conn |> put_status(:not_found) |> text("There is no such image.")
    end
  end
end
