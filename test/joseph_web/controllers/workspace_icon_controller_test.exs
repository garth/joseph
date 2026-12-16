defmodule JosephWeb.WorkspaceIconControllerTest do
  use JosephWeb.ConnCase

  import Joseph.ImageFixtures

  alias Joseph.Widgets.Images
  alias Joseph.Workspaces.Icons

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>)

  setup do
    {:ok, _} = Icons.set("repo", "app", png(32, 32), "test")
    {:ok, _} = Icons.set("named", "clients/acme", @svg, "test")
    :ok
  end

  test "serves the icon with its type, nosniff and a sandbox", %{conn: conn} do
    conn = get(conn, "/workspace-icons/repo/app")

    assert response(conn, 200) == png(32, 32)
    assert get_resp_header(conn, "content-type") == ["image/png"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    assert get_resp_header(conn, "content-security-policy") == [
             "default-src 'none'; style-src 'unsafe-inline'; img-src data:; sandbox"
           ]

    assert get_resp_header(conn, "cross-origin-resource-policy") == ["same-origin"]
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
    assert get_resp_header(conn, "etag") == [~s("#{Images.digest(png(32, 32))}")]
  end

  test "serves a named workspace's SVG at its name in parts", %{conn: conn} do
    url = Icons.url("named", "clients/acme", "x")
    assert url == "/workspace-icons/named/clients/acme?v=x"

    conn = get(conn, url)
    assert response(conn, 200) == @svg
    assert get_resp_header(conn, "content-type") == ["image/svg+xml"]
  end

  test "an unchanged icon is answered 304", %{conn: conn} do
    sha = Images.digest(png(32, 32))

    for header <- [~s("#{sha}"), ~s(W/"#{sha}"), ~s("other", "#{sha}"), "*"] do
      conn = conn |> put_req_header("if-none-match", header) |> get("/workspace-icons/repo/app")
      assert response(conn, 304) == "", header
    end

    conn =
      conn |> put_req_header("if-none-match", ~s("other")) |> get("/workspace-icons/repo/app")

    assert response(conn, 200) == png(32, 32)
  end

  test "an icon that is not there, or was cleared, is not found", %{conn: conn} do
    {:ok, _} = Icons.clear("repo", "app")

    for path <- [
          "/workspace-icons/repo/app",
          "/workspace-icons/repo/other",
          "/workspace-icons/widget/app",
          "/workspace-icons/named/clients",
          "/workspace-icons/named/clients/acme/more"
        ] do
      assert conn |> get(path) |> response(404), path
    end
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert redirected_to(get(conn, "/workspace-icons/repo/app")) == "/login"
  end
end
