defmodule JosephWeb.NewDeviceNoticeTest do
  # A page that is open says so when another device logs in.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Auth

  defp notice(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#flash-info")
    |> LazyHTML.text()
  end

  test "an open page says what logged in and how, and where to log it out", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/memory")
    refute has_element?(view, "#flash-info")

    link = Auth.create_login_link()
    {:ok, _device, device_token} = Auth.log_in_with_code(link.code, "Joseph app on Android")

    text = notice(view)
    assert text =~ "Joseph app on Android logged in with a login code just now."
    assert text =~ "open Settings and log it out under Logged-in browsers"
    refute text =~ device_token
    refute text =~ link.code
  end

  test "a login with the password is told the same way", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/memory")

    :ok = Auth.set_password("correct horse battery")
    {:ok, _device, _} = Auth.log_in_with_password("correct horse battery", "Firefox on Windows")

    assert notice(view) =~ "Firefox on Windows logged in with the password just now."
  end

  test "a device's own page says nothing of its own login", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/memory")

    send(view.pid, {:device_logged_in, device})

    refute has_element?(view, "#flash-info")
  end
end
