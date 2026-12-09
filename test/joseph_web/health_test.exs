defmodule JosephWeb.HealthTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  # A repository that is never started, which is what a database that
  # cannot be reached looks like to a caller.
  defmodule DownRepo do
    use Ecto.Repo, otp_app: :joseph, adapter: Ecto.Adapters.SQLite3
  end

  @moduletag :logged_out

  test "GET /health answers 200 without a login", %{conn: conn} do
    conn = get(conn, "/health")

    assert json_response(conn, 200) == %{"status" => "ok"}
    # Nothing is set that would start a session.
    assert conn.resp_cookies == %{}
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "it writes nothing to the log", %{conn: conn} do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    assert capture_log(fn -> get(conn, "/health") end) == ""
    # A page that goes through the router is logged, so the check means something.
    assert capture_log(fn -> get(conn, "/login") end) =~ "GET /login"
  end

  test "it answers 503 when the database does not", %{conn: conn} do
    conn =
      conn
      |> Map.merge(%{method: "GET", request_path: "/health", path_info: ["health"]})
      |> JosephWeb.Health.call(JosephWeb.Health.init(repo: DownRepo))

    assert conn.halted
    assert json_response(conn, 503) == %{"status" => "unavailable"}
  end

  test "only /health itself is answered, and only to a GET", %{conn: conn} do
    for path <- ["/healthz", "/up", "/health/more"] do
      assert conn |> get(path) |> response(404)
    end

    assert conn |> post("/health") |> response(404)
    assert conn |> head("/health") |> response(200) == ""
  end

  test "the favicon is served without a login and the pages link it", %{conn: conn} do
    icon = get(conn, "/favicon.ico")
    # An ICO file starts with two zero bytes and the type 1.
    assert <<0, 0, 1, 0, _rest::binary>> = response(icon, 200)

    html = conn |> get(~p"/login") |> html_response(200)
    assert html =~ ~s(<link rel="icon" href="/favicon.ico")

    for path <- ["/icons/icon.svg", "/icons/favicon-32.png", "/icons/apple-touch-icon.png"] do
      assert response(get(conn, path), 200)
    end
  end
end
