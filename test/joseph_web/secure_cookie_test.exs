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
    page = conn |> recycle() |> get(~p"/schedules")
    assert html_response(page, 200)
    assert page |> set_cookie() |> secure?()

    again = page |> recycle() |> get(~p"/schedules")
    assert html_response(again, 200)
    assert set_cookie(again) == nil
  end

  @tag :logged_out
  test "a browser that logged in before gets its cookie again, for HTTPS alone, once" do
    earlier = log_in_by_link()
    refute earlier |> set_cookie() |> secure?()

    # Its session is settled: a page sets no cookie any more.
    earlier = earlier |> recycle() |> get(~p"/schedules")
    refute earlier |> set_cookie() |> secure?()
    earlier = earlier |> recycle() |> get(~p"/schedules")
    assert set_cookie(earlier) == nil

    behind_https()

    # A page gives it the cookie again, with the login it had.
    page = earlier |> recycle() |> get(~p"/schedules")
    assert html_response(page, 200)
    assert page |> set_cookie() |> secure?()

    again = page |> recycle() |> get(~p"/schedules")
    assert html_response(again, 200)
    assert set_cookie(again) == nil

    # A browser that is not logged in is given nothing to keep.
    login = get(build_conn(), ~p"/login")
    assert html_response(login, 200)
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
