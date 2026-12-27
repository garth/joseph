defmodule JosephWeb.SecureCookieTest do
  # Changes the endpoint's own address, so not beside other tests.
  use JosephWeb.ConnCase

  @cookie "_joseph_key"

  # The endpoint as a server with `JOSEPH_URL=https://joseph.example` has
  # it, until the test ends.
  defp behind_https do
    before = Application.get_env(:joseph, JosephWeb.Endpoint)
    now = Keyword.put(before, :url, host: "joseph.example", scheme: "https", port: 443)

    Application.put_env(:joseph, JosephWeb.Endpoint, now)
    :ok = JosephWeb.Endpoint.config_change([{JosephWeb.Endpoint, now}], [])

    on_exit(fn ->
      Application.put_env(:joseph, JosephWeb.Endpoint, before)
      :ok = JosephWeb.Endpoint.config_change([{JosephWeb.Endpoint, before}], [])
    end)

    assert JosephWeb.Endpoint.url() == "https://joseph.example"
  end

  # A login as a browser makes one, and the cookie it is given.
  defp log_in_by_link do
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    conn = post(build_conn(), ~p"/login/link", login: %{token: token})
    assert redirected_to(conn) == "/"
    conn
  end

  defp set_cookie(conn) do
    Enum.find(get_resp_header(conn, "set-cookie"), &String.starts_with?(&1, @cookie <> "="))
  end

  defp secure?(header), do: header |> String.downcase() |> String.contains?("; secure")

  @tag :logged_out
  test "served over plain HTTP, the cookie is as it was" do
    refute JosephWeb.Endpoint.secure_cookie?()
    refute JosephWeb.Endpoint.session_options()[:secure]

    conn = log_in_by_link()
    refute conn |> set_cookie() |> secure?()
    assert conn.resp_cookies[@cookie][:secure] in [nil, false]
  end

  # The cookie is all a device needs to open the editor's terminal, and a
  # cross-site page could send the browser to plain HTTP at the same host
  # name, where it went out in the clear to whatever answered.
  @tag :logged_out
  test "with an HTTPS address, the cookie is for HTTPS alone" do
    behind_https()
    assert JosephWeb.Endpoint.secure_cookie?()
    assert JosephWeb.Endpoint.session_options()[:secure] == true

    conn = log_in_by_link()
    header = set_cookie(conn)
    assert secure?(header)
    assert header =~ "HttpOnly"
    assert header =~ "SameSite=Lax"
    # The same cookie, under the same name: nobody is logged out by this.
    assert conn.resp_cookies[@cookie].value != ""

    # The login holds. The first page puts its forgery token in the
    # session, as it always did, and after that the cookie is not sent
    # again with every page.
    page = conn |> recycle() |> get(~p"/")
    assert html_response(page, 200)
    assert page |> set_cookie() |> secure?()

    again = page |> recycle() |> get(~p"/")
    assert html_response(again, 200)
    assert set_cookie(again) == nil
  end

  @tag :logged_out
  test "a browser that logged in before gets its cookie again, for HTTPS alone, once" do
    earlier = log_in_by_link()
    refute earlier |> set_cookie() |> secure?()

    # Its session is settled: a page sets no cookie any more.
    earlier = earlier |> recycle() |> get(~p"/")
    refute earlier |> set_cookie() |> secure?()
    earlier = earlier |> recycle() |> get(~p"/")
    assert set_cookie(earlier) == nil

    behind_https()

    # A page gives it the cookie again, with the login it had.
    page = earlier |> recycle() |> get(~p"/")
    assert html_response(page, 200)
    assert page |> set_cookie() |> secure?()

    again = page |> recycle() |> get(~p"/")
    assert html_response(again, 200)
    assert set_cookie(again) == nil

    # A browser that is not logged in is given nothing to keep.
    login = get(build_conn(), ~p"/login")
    assert html_response(login, 200)
  end

  # A browser can open the editor from a bookmark and never ask for a
  # page of the app.
  @tag :logged_out
  test "the editor's page gives a browser that logged in before its cookie again too" do
    Joseph.EditorUpstream.start()

    folder =
      Path.join([Joseph.Paths.get(:workspaces), "sc#{System.unique_integer([:positive])}", "w"])

    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf(Path.dirname(folder)) end)

    Joseph.Repo.insert!(%Joseph.Workspaces.Workspace{
      type: "repo",
      repo: "demo",
      branch: "b",
      path: folder
    })

    earlier = log_in_by_link()
    refute earlier |> set_cookie() |> secure?()

    behind_https()

    bookmark = fn conn ->
      conn
      |> recycle()
      |> put_req_header("sec-fetch-site", "none")
      |> put_req_header("sec-fetch-dest", "document")
      |> put_req_header("sec-fetch-mode", "navigate")
      |> get("/vscode/?folder=" <> folder)
    end

    page = bookmark.(earlier)
    assert response(page, 200)
    header = set_cookie(page)
    assert secure?(header)
    assert header =~ "HttpOnly"

    # Once, and with the login it had.
    again = bookmark.(page)
    assert response(again, 200)
    assert set_cookie(again) == nil
  end

  # A bookmark can name a folder that is no longer a workspace's, and the
  # editor can be restarting when it is opened. Such a browser may never
  # ask for another page.
  @tag :logged_out
  test "the editor's page renews the cookie when all it can do is refuse" do
    import ExUnit.CaptureLog

    Joseph.EditorUpstream.start()
    stale = log_in_by_link()
    restarting = log_in_by_link()
    behind_https()

    bookmark = fn conn ->
      conn
      |> recycle()
      |> put_req_header("sec-fetch-site", "none")
      |> put_req_header("sec-fetch-dest", "document")
      |> put_req_header("sec-fetch-mode", "navigate")
      |> get("/vscode/?folder=/made/up/and/gone")
    end

    {refused, _log} = with_log(fn -> bookmark.(stale) end)
    assert html_response(refused, 403)
    assert refused |> set_cookie() |> secure?()

    capture_log(fn -> assert Joseph.Editor.Guard.restart() == :asked end)
    held = bookmark.(restarting)
    assert html_response(held, 503)
    assert held |> set_cookie() |> secure?()
    refute_received {:editor_request, _}
  end

  @tag :logged_out
  test "the editor reads the session the same way, and sets no cookie" do
    socket = Joseph.EditorUpstream.start()
    behind_https()
    conn = log_in_by_link()

    answer =
      conn
      |> recycle()
      |> put_req_header("sec-fetch-site", "same-origin")
      |> get("/vscode/static/x.js")

    assert response(answer, 200)
    assert set_cookie(answer) == nil
    assert is_binary(socket)
  end
end
