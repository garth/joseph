defmodule JosephWeb.WorkspaceIconController do
  @moduledoc """
  Serves a project's icon (`Joseph.Workspaces.Icons`) to logged-in
  browsers only, at `/workspace-icons/<kind>/<name>`, where `<name>` may
  have several parts for a named workspace.

  The icon is sent with the type `Joseph.Workspaces.IconImage` told from
  its bytes when it was kept. The browser is told not to guess another
  type, and the response is sandboxed with no sources allowed but the
  styles and pictures an SVG holds in itself, so an SVG opened as a page
  runs nothing and fetches nothing. The web app shows icons only in an
  `<img>`, where an SVG never runs script.

  The ETag is the icon's SHA-256. As with a widget's pictures, the browser
  may keep a copy but must ask again each time it shows it (`no-cache`), so
  a kept copy is not shown once the device has logged out; the answer is
  then 304 with no bytes. The address carries the start of the SHA-256
  (`?v=`), so a new icon has a new address.
  """

  use JosephWeb, :controller

  alias Joseph.Workspaces.Icons

  def show(conn, %{"kind" => kind, "name" => parts}) when is_list(parts) do
    case Icons.get(kind, Enum.join(parts, "/")) do
      nil -> conn |> put_status(:not_found) |> text("There is no such icon.")
      icon -> serve(conn, icon)
    end
  end

  defp serve(conn, icon) do
    etag = ~s("#{icon.sha256}")

    conn =
      conn
      |> put_resp_content_type(icon.type, nil)
      |> put_resp_header("content-disposition", "inline")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header(
        "content-security-policy",
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; sandbox"
      )
      |> put_resp_header("cross-origin-resource-policy", "same-origin")
      |> put_resp_header("cache-control", "private, no-cache")
      |> put_resp_header("etag", etag)

    tags = conn |> get_req_header("if-none-match") |> Enum.flat_map(&tags/1)

    if etag in tags or "*" in tags,
      do: send_resp(conn, 304, ""),
      else: send_resp(conn, 200, icon.data)
  end

  defp tags(header) do
    header
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.replace_prefix("W/", "")))
  end
end
