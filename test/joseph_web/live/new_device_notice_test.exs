defmodule JosephWeb.NewDeviceNoticeTest do
  # A page that is open says so when another device logs in, and one
  # opened later says what it missed.
  use JosephWeb.ConnCase

  import JosephWeb.OverlayHelpers, only: [found?: 3, text: 3]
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
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#flash-info")

    link = Auth.create_login_link()
    {:ok, _device, device_token} = Auth.log_in_with_code(link.code, "Joseph app on Android")

    text = notice(view)

    assert text =~
             ~r/New login with a login code at \d\d:\d\d UTC on \d+ \w+, from a browser reported as Joseph app on Android \(ID [0-9a-f]{8}\)\./

    assert text =~ "open Settings and log it out under Logged-in browsers"
    refute text =~ device_token
    refute text =~ link.code
  end

  test "a login with the password is told the same way", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    :ok = Auth.set_password("correct horse battery")
    {:ok, _device, _} = Auth.log_in_with_password("correct horse battery", "Firefox on Windows")

    assert notice(view) =~
             ~r/New login with the password at .*reported as Firefox on Windows \(ID [0-9a-f]{8}\)\./
  end

  test "a second login while the first is still shown is added to it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")
    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Safari on iOS")

    text = notice(view)
    assert text =~ "2 new logins: with a login code at "
    assert text =~ ~r/reported as Chrome on Linux \(ID [0-9a-f]{8}\); with a login code at /
    assert text =~ ~r/reported as Safari on iOS \(ID [0-9a-f]{8}\)\. If one was not you/
  end

  # Each login is broadcast by its own caller once it is in the database,
  # so two at once can arrive in the other order.
  test "logins told in the other order are listed in the order they were made",
       %{conn: conn, device: device} do
    {:ok, first, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")
    {:ok, second, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Safari on iOS")
    Auth.logins_seen(device, [first.id, second.id])

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#flash-info")
    send(view.pid, {:device_logged_in, second})
    send(view.pid, {:device_logged_in, first})

    ids = [first.id, second.id]
    assert_push_event view, "logins_shown", %{ids: [_]}
    assert_push_event view, "logins_shown", %{ids: ^ids}
    assert notice(view) =~ ~r/Chrome on Linux.*Safari on iOS/
  end

  test "a page opened after a login it missed shows it, and only once it was on screen",
       %{conn: conn} do
    {:ok, chrome, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")
    id = chrome.id

    {:ok, view, _html} = live(conn, ~p"/")
    assert notice(view) =~ "reported as Chrome on Linux"
    assert_push_event view, "logins_shown", %{ids: [^id], notice: text}
    # The browser finds this text on the page before it says so.
    assert notice(view) =~ text
    render_hook(element(view, "#visibility"), "logins_seen", %{"ids" => [id]})

    {:ok, again, _html} = live(conn, ~p"/")
    refute has_element?(again, "#flash-info")
  end

  # A page in the background, or one that lost its connection before the
  # notice reached it, did not show it, so the next page does.
  test "a page that never said the notice was on screen leaves it for the next",
       %{conn: conn} do
    {:ok, _, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")

    {:ok, view, _html} = live(conn, ~p"/")
    assert notice(view) =~ "reported as Chrome on Linux"

    {:ok, again, _html} = live(conn, ~p"/")
    assert notice(again) =~ "reported as Chrome on Linux"
  end

  test "a login told to an open page is shown again by the next until it is seen",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, safari, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Safari on iOS")
    id = safari.id
    assert notice(view) =~ "reported as Safari on iOS"
    assert_push_event view, "logins_shown", %{ids: [^id]}

    {:ok, again, _html} = live(conn, ~p"/")
    assert notice(again) =~ "reported as Safari on iOS"

    render_hook(element(again, "#visibility"), "logins_seen", %{"ids" => [id]})
    {:ok, third, _html} = live(conn, ~p"/")
    refute has_element?(third, "#flash-info")
  end

  # The user logs in again before anyone was told of the login before
  # theirs, so their new session is the first that can say so.
  test "a new session shows a login made before it that nobody was told of", %{device: device} do
    :ok = Auth.mark_alerted([device])
    code = fn -> Auth.create_login_link().code end
    {:ok, intruder, _} = Auth.log_in_with_code(code.(), "Chrome on Windows")
    {:ok, _again, token} = Auth.log_in_with_code(code.(), "Chrome on Linux")
    conn = Plug.Test.init_test_session(build_conn(), %{"device_token" => token})

    {:ok, view, _html} = live(conn, ~p"/")
    assert notice(view) =~ "New login with a login code"
    assert notice(view) =~ "(ID #{Auth.short_id(intruder)})"

    render_hook(element(view, "#visibility"), "logins_seen", %{"ids" => [intruder.id]})
    {:ok, next, _html} = live(conn, ~p"/")
    refute has_element?(next, "#flash-info")
  end

  # The notice names a login by its time and ID, and Settings lists the
  # browsers with the same, so the one to log out can be found even when
  # two report the same name. An open list gains the new one at once.
  test "an open Settings lists a new login with the time and ID its notice gives",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?settings=1")
    render(view)
    assert found?(view, "settings", "#settings-panel")

    {:ok, chrome, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Chrome on Linux")
    text = notice(view)

    assert found?(view, "settings", "#device-#{chrome.id}")
    login = text(view, "settings", "#device-#{chrome.id}-login")
    id = text(view, "settings", "#device-#{chrome.id}-id")

    assert login == Auth.login_time(chrome)
    assert id == "ID #{String.slice(chrome.id, 0, 8)}"
    assert text =~ "at #{login}, from a browser reported as Chrome on Linux (#{id})"
  end

  test "a device's own page says nothing of its own login", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/")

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
        "p256dh" =>
          Base.url_encode64(elem(:crypto.generate_key(:ecdh, :prime256v1), 0), padding: false),
        "auth" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }
    }

    :ok = Joseph.Push.subscribe(old, subscription)

    {:ok, view, _html} = live(conn, ~p"/")
    render_hook(element(view, "#push-claim"), "push_claim", subscription)

    assert %Subscription{device_id: id} =
             Joseph.Repo.get_by(Subscription, endpoint: "https://push.example/same-browser")

    assert id == device.id
    refute id == old.id

    # With other keys it is not this browser's, and the log says so.
    {other, _private} = Joseph.Push.Message.generate_key()
    :ok = Joseph.Push.subscribe(old, put_in(subscription["endpoint"], "https://push.example/old"))

    refused =
      subscription
      |> put_in(["endpoint"], "https://push.example/old")
      |> put_in(["keys", "p256dh"], Joseph.Push.Message.b64(other))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        render_hook(element(view, "#push-claim"), "push_claim", refused)
      end)

    assert log =~ "push subscription of device #{Joseph.Auth.short_id(device)} was refused"
  end
end
