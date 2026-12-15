defmodule JosephWeb.NewDeviceNoticeTest do
  # A page that is open says so when another device logs in, and one
  # opened later says what it missed.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Auth
  alias Joseph.Push.Subscription

  defp notice(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#flash-info")
    |> LazyHTML.text()
  end

  test "an open page says how and when, what the browser reported, and where to log it out",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/schedules")
    refute has_element?(view, "#flash-info")

    link = Auth.create_login_link()
    {:ok, _device, device_token} = Auth.log_in_with_code(link.code, "Joseph app on Android")

    text = notice(view)

    assert text =~
             ~r/New login with a login code at \d\d:\d\d UTC on \d+ \w+, from a browser reported as Joseph app on Android\./

    assert text =~ "open Settings and log it out under Logged-in browsers"
    refute text =~ device_token
    refute text =~ link.code
  end

  test "a login with the password is told the same way", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/schedules")

    :ok = Auth.set_password("correct horse battery")
    {:ok, _device, _} = Auth.log_in_with_password("correct horse battery", "Firefox on Windows")

    assert notice(view) =~ ~r/New login with the password at .*reported as Firefox on Windows\./
  end

  test "a second login while the first is still shown is added to it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/schedules")

    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")
    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Safari on iOS")

    text = notice(view)
    assert text =~ "2 new logins: with a login code at "
    assert text =~ "reported as Chrome on Linux; with a login code at "
    assert text =~ "reported as Safari on iOS. If one was not you"
  end

  test "a page opened after a login it missed shows it, and only once", %{conn: conn} do
    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")

    {:ok, view, _html} = live(conn, ~p"/schedules")
    assert notice(view) =~ "reported as Chrome on Linux"

    {:ok, again, _html} = live(conn, ~p"/schedules")
    refute has_element?(again, "#flash-info")
  end

  test "a device's own page says nothing of its own login", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/schedules")

    send(view.pid, {:device_logged_in, device})

    refute has_element?(view, "#flash-info")
  end

  # A browser that lost its cookie and logged in again still has its
  # subscription, under its old device record. Its pages claim it.
  test "a page claims this browser's push subscription for its device",
       %{conn: conn, device: device} do
    {:ok, old, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Same browser")

    subscription = %{
      "endpoint" => "https://push.example/same-browser",
      "keys" => %{
        "p256dh" => Base.url_encode64(<<4>> <> :crypto.strong_rand_bytes(64), padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }
    }

    :ok = Joseph.Push.subscribe(old, subscription)

    {:ok, view, _html} = live(conn, ~p"/schedules")
    render_hook(element(view, "#push-claim"), "push_claim", subscription)

    assert %Subscription{device_id: id} =
             Joseph.Repo.get_by(Subscription, endpoint: "https://push.example/same-browser")

    assert id == device.id
    refute id == old.id
  end
end
