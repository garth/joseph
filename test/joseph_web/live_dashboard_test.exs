defmodule JosephWeb.LiveDashboardTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  @path "/dashboard/live/home"

  # LiveDashboard's own forms have no ids, which LiveViewTest warns about
  # on every render.
  setup do
    previous = Application.get_env(:phoenix_live_view, :test_warnings)
    Application.put_env(:phoenix_live_view, :test_warnings, missing_form_id: :ignore)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_live_view, :test_warnings, previous),
        else: Application.delete_env(:phoenix_live_view, :test_warnings)
    end)
  end

  @tag :logged_out
  test "a browser that is not logged in is sent to the login page", %{conn: conn} do
    assert redirected_to(get(conn, "/dashboard/live")) == "/login"
    assert redirected_to(get(conn, @path)) == "/login"
    assert redirected_to(get(conn, "/dashboard/live/metrics")) == "/login"
  end

  @tag :logged_out
  test "the LiveView socket refuses a session with no device", %{conn: conn} do
    conn = init_test_session(conn, %{})
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, @path)
  end

  test "a revoked device cannot mount it", %{conn: conn, device: device} do
    Joseph.Auth.revoke_device(device.id)
    assert redirected_to(get(conn, @path)) == "/login"
  end

  test "a logged-in device sees the dashboard", %{conn: conn} do
    {:ok, _view, html} = live(conn, @path)
    assert html =~ "Joseph"
  end

  test "it shows Joseph's metrics", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/dashboard/live/metrics?nav=joseph")
    assert html =~ "joseph.sessions.count"
  end

  test "the OS Data page shows the host's CPU, memory and disks", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/dashboard/live/os_mon")
    assert html =~ "CPU"
    assert html =~ "Memory"
    refute html =~ "OS Data is not enabled"
  end

  test "the Ecto Stats page shows Joseph's database", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/dashboard/live/ecto_stats?nav=table_size")
    assert html =~ "Joseph.Repo"
    assert html =~ "sessions"
    refute html =~ "No Ecto repository"
  end

  test "no page can kill a process or log requests", %{conn: conn} do
    pid = Phoenix.LiveDashboard.PageBuilder.encode_pid(self())
    {:ok, view, _html} = live(conn, "/dashboard/live/processes?info=#{pid}")
    assert render(view) =~ "Current stacktrace"
    refute render(view) =~ "Kill process"

    error =
      assert_raise Phoenix.LiveDashboard.PageNotFound, fn ->
        get(conn, "/dashboard/live/request_logger")
      end

    assert Plug.Exception.status(error) == 404
  end
end
