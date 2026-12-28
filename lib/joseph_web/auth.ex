defmodule JosephWeb.Auth do
  @moduledoc """
  Ties a browser to its device (`Joseph.Auth`): the plugs that read and
  require a logged-in device, the same check for LiveViews, and logging in
  and out.
  """

  use JosephWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  require Logger

  alias Joseph.Auth

  @session_key "device_token"
  # Set in a session whose cookie has been sent as `secure`.
  @secure_key "secure"
  # When the session's cookie was last renewed, in seconds since 1970, and
  # how old that may be before a page renews it.
  @renewed_key "renewed"
  @renew_after 7 * 24 * 60 * 60
  # How often an open page's device is looked up again.
  @recheck 60_000

  @doc "Plug: assigns `:current_device`, or `nil` when the browser is not logged in."
  def fetch_device(conn, _opts) do
    device = conn |> get_session(@session_key) |> Auth.get_device_by_token()
    if device, do: Auth.touch(device)
    assign(conn, :current_device, device)
  end

  @doc """
  Plug: gives a logged-in browser its session cookie again, once, when
  the cookie is now set for HTTPS alone (`JosephWeb.Endpoint.secure_cookie?/0`)
  and this browser's was set before that. A session cookie is otherwise
  sent only when the session changes, so a browser that logged in earlier
  would keep one it sends in the clear until it logged in again. The mark
  in the session is what makes it change. For pages only: nothing else
  needs to carry a cookie back. The editor's page is one of them
  (`JosephWeb.EditorProxy`), since a browser can open it without asking
  for a page of the app first.
  """
  def secure_cookie(conn, _opts) do
    if conn.assigns[:current_device] && JosephWeb.Endpoint.secure_cookie?() &&
         get_session(conn, @secure_key) != true do
      put_session(conn, @secure_key, true)
    else
      conn
    end
  end

  @doc """
  Plug: gives a logged-in browser its session cookie again when it was
  last set more than a week ago. A browser counts the cookie's lifetime
  (`JosephWeb.Endpoint`) from when it was set, and it is otherwise set
  only when the session changes, so a browser in daily use would forget
  its login that long after it logged in. A page that stays open asks for
  this once a day (`/login/renew`, `assets/js/keep_login.js`). How long a
  device stays logged in is not decided here but in `Joseph.Auth`. For
  pages only, as `secure_cookie/2` is.
  """
  def renew_cookie(conn, _opts) do
    now = System.os_time(:second)

    if conn.assigns[:current_device] && not renewed?(get_session(conn, @renewed_key), now),
      do: put_session(conn, @renewed_key, now),
      else: conn
  end

  defp renewed?(at, now), do: is_integer(at) and abs(now - at) < @renew_after

  @doc "Plug: sends a browser that is not logged in to the login page."
  def require_device(conn, _opts) do
    if conn.assigns[:current_device] do
      conn
    else
      conn |> redirect(to: ~p"/login") |> halt()
    end
  end

  @doc "Plug: sends a browser that is already logged in to the dashboard."
  def redirect_if_logged_in(conn, _opts) do
    if conn.assigns[:current_device] do
      conn |> redirect(to: ~p"/") |> halt()
    else
      conn
    end
  end

  @doc "Starts a fresh session for `device` and goes to the dashboard."
  def log_in(conn, device, token) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(@session_key, token)
    |> put_session(@secure_key, JosephWeb.Endpoint.secure_cookie?())
    |> put_session(@renewed_key, System.os_time(:second))
    |> put_session(:live_socket_id, Auth.live_socket_id(device.id))
    |> redirect(to: ~p"/")
  end

  @doc "Revokes the browser's device and clears its session."
  def log_out(conn) do
    if device = conn.assigns[:current_device], do: Auth.revoke_device(device.id, device)

    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> redirect(to: ~p"/login")
  end

  @doc """
  `on_mount` for LiveViews that need a logged-in device.

  `:require_device` also tracks the page in `JosephWeb.Presence`, which
  holds push notifications back while the user is on it, and shows the
  logins of other devices (`watch_logins/1`). `:device_only` checks the
  device and does neither, for pages such as LiveDashboard that are not
  part of the conversation: LiveDashboard draws no flash to show a login
  in, and the next page of the app's own that the device opens shows it.

  With both, a page that connects notes that its device is in use, since
  a page that lost its connection comes back without a request. One that
  stays open looks its device up again every minute, which notes the same
  and sends the page to log in once the device is logged out, should it
  not have heard.
  """
  def on_mount(:device_only, _params, session, socket) do
    case Auth.get_device_by_token(session[@session_key]) do
      nil -> {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}
      device -> socket |> Phoenix.Component.assign(:current_device, device) |> check_in()
    end
  end

  def on_mount(:require_device, params, session, socket) do
    case Auth.get_device_by_token(session[@session_key]) do
      nil ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}

      device ->
        device = time_zone(device, socket)

        with {:cont, socket} <-
               socket |> Phoenix.Component.assign(:current_device, device) |> check_in(),
             do: {:cont, socket |> track(params) |> watch_logins()}
    end
  end

  defp check_in(socket) do
    id = socket.assigns.current_device.id

    cond do
      not Phoenix.LiveView.connected?(socket) -> {:cont, socket}
      Auth.check_in(id) -> {:cont, keep_checking(socket, id)}
      # Logged out since it was looked up.
      true -> {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}
    end
  end

  defp keep_checking(socket, id) do
    check_later()

    Phoenix.LiveView.attach_hook(socket, :check_device, :handle_info, fn
      {__MODULE__, :check_device}, socket ->
        if Auth.check_in(id) do
          check_later()
          {:halt, socket}
        else
          {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/login")}
        end

      _message, socket ->
        {:cont, socket}
    end)
  end

  defp check_later do
    recheck = Application.get_env(:joseph, __MODULE__, [])[:recheck] || @recheck
    Process.send_after(self(), {__MODULE__, :check_device}, recheck)
  end

  # A page that is open says so when another device logs in, since its
  # user may not be the one who did (`Joseph.Auth.subscribe/0`). The
  # notification the other devices get is `Joseph.Push.Notifier`'s; this
  # reaches a page that is in use, and the app, which takes no
  # notifications. When it connects, which it does again after a lost
  # connection, it also shows the logins of the last day that this
  # device has not been shown, and those nobody has been told of, which
  # can be from before its own (`Joseph.Auth.unseen_logins/1`). Logins
  # that come while one notice is still up are added to it, not put in
  # its place.
  #
  # A login counts as shown when the browser says the notice is on
  # screen: the page sends the ids and the text it shows
  # (`"logins_shown"`), and the Visibility hook sends the ids back as
  # `"logins_seen"` once the page is visible and still shows that text
  # (`Joseph.Auth.logins_seen/2`). A page in the background, one whose
  # notice was replaced there, or one whose connection is lost first,
  # leaves them for the next.
  #
  # The page also claims this browser's push subscription for this
  # device (the PushClaim hook): a browser that lost its cookie and
  # logged in again keeps its subscription, which the server still has
  # under its old device record.
  defp watch_logins(socket) do
    own = socket.assigns.current_device

    socket =
      if Phoenix.LiveView.connected?(socket) do
        Auth.subscribe()
        show_logins(socket, Auth.unseen_logins(own))
      else
        socket
      end

    socket
    |> Phoenix.LiveView.attach_hook(:new_device, :handle_info, fn
      {:device_logged_in, %Auth.Device{id: id}}, socket when id == own.id ->
        {:halt, socket}

      {:device_logged_in, %Auth.Device{} = device}, socket ->
        # Settings, if open, lists the device the notice names, so that
        # it can be logged out at once.
        Phoenix.LiveView.send_update(JosephWeb.SettingsComponent,
          id: JosephWeb.SettingsComponent.id(),
          changed: [:devices]
        )

        {:halt, show_logins(socket, [device])}

      _message, socket ->
        {:cont, socket}
    end)
    |> Phoenix.LiveView.attach_hook(:push_claim, :handle_event, fn
      "push_claim", subscription, socket ->
        with {:error, _} <- Joseph.Push.subscribe(socket.assigns.current_device, subscription) do
          Logger.warning(
            "The push subscription of device #{Auth.short_id(socket.assigns.current_device)} " <>
              "was refused, so it gets no notifications. Settings on it says so."
          )
        end

        {:halt, socket}

      "logins_seen", %{"ids" => ids}, socket when is_list(ids) ->
        Auth.logins_seen(socket.assigns.current_device, Enum.filter(ids, &is_binary/1))
        {:halt, socket}

      _event, _params, socket ->
        {:cont, socket}
    end)
  end

  defp show_logins(socket, []), do: socket

  defp show_logins(socket, devices) do
    notice = socket.assigns[:new_logins_notice]

    # The notice up now is this hook's own until it is closed or another
    # takes its place.
    shown =
      if notice && Phoenix.Flash.get(socket.assigns.flash, :info) == notice,
        do: socket.assigns.new_logins,
        else: []

    # In the order they logged in: two logins at once can be broadcast in
    # the other order.
    devices = (shown ++ devices) |> Enum.uniq_by(& &1.id) |> Enum.sort_by(& &1.login_seq)
    notice = new_device_notice(devices)

    socket
    |> Phoenix.Component.assign(new_logins: devices, new_logins_notice: notice)
    |> Phoenix.LiveView.put_flash(:info, notice)
    |> Phoenix.LiveView.push_event("logins_shown", %{
      ids: Enum.map(devices, & &1.id),
      notice: notice
    })
  end

  @doc """
  What a page says when other devices have logged in: how and when
  first, then the name each browser reported.
  """
  def new_device_notice([%Auth.Device{} = device]) do
    "New login #{Auth.login_line(device)}. If this was not you, open Settings " <>
      "and log it out under Logged-in browsers."
  end

  def new_device_notice([_ | _] = devices) do
    "#{length(devices)} new logins: #{Enum.map_join(devices, "; ", &Auth.login_line/1)}. " <>
      "If one was not you, open Settings and log it out under Logged-in browsers."
  end

  # The browser sends its time zone when a page connects (`time_zone` in
  # the connect params, set in app.js). A name the zone database does not
  # know is dropped, and the device keeps the zone it had.
  defp time_zone(device, socket) do
    with true <- Phoenix.LiveView.connected?(socket),
         %{"time_zone" => zone} <- Phoenix.LiveView.get_connect_params(socket),
         {:ok, device} <- Auth.report_time_zone(device, zone) do
      device
    else
      _ -> device
    end
  end

  # Lets the server know that this device has this page open, and takes the
  # browser's word for whether the page is on screen (the Visibility hook).
  defp track(socket, params) do
    device_id = socket.assigns.current_device.id

    if Phoenix.LiveView.connected?(socket) do
      {:ok, _} = JosephWeb.Presence.track_page(device_id, view_name(socket.view, params))
    end

    Phoenix.LiveView.attach_hook(socket, :visibility, :handle_event, fn
      # The same event carries the browser's zone again, since a laptop or
      # a phone can change zone while a page stays open.
      "visibility", %{"visible" => visible?} = params, socket when is_boolean(visible?) ->
        JosephWeb.Presence.set_visible(device_id, visible?)

        case Auth.report_time_zone(socket.assigns.current_device, params["time_zone"]) do
          {:ok, device} -> {:halt, Phoenix.Component.assign(socket, :current_device, device)}
          {:error, _} -> {:halt, socket}
        end

      # Whether the user is using the page (the Activity hook): on screen,
      # and how long ago they last touched it, or null when the page does
      # not know.
      "activity", %{"visible" => visible?} = params, socket when is_boolean(visible?) ->
        idle_ms = if is_integer(params["idle_ms"]), do: params["idle_ms"]
        JosephWeb.Presence.report_activity(device_id, visible?, idle_ms)
        {:halt, socket}

      _event, _params, socket ->
        {:cont, socket}
    end)
  end

  defp view_name(JosephWeb.DashboardLive, _params), do: "dashboard"
  defp view_name(JosephWeb.SessionLive, %{"id" => id}), do: "session:" <> id
  defp view_name(_view, _params), do: "other"

  @doc """
  What the login page and the settings page say when the throttle
  (`Joseph.Auth.Throttle`) refuses a try: `{:wait, seconds}` while wrong
  guesses hold tries off, or `:unavailable` when it did not answer.
  `noun` names what was guessed, such as "passwords".
  """
  def held_off_message({:wait, seconds}, noun),
    do: "Too many wrong #{noun}. Try again in #{wait_words(seconds)}."

  def held_off_message(:unavailable, _noun),
    do: "The server could not check that just now. Try again shortly."

  defp wait_words(seconds) when seconds < 90, do: "#{seconds} seconds"
  defp wait_words(seconds), do: "#{div(seconds + 59, 60)} minutes"

  @doc "A short name for a browser, from its User-Agent header."
  def device_name(conn) do
    agent = conn |> get_req_header("user-agent") |> List.first() || ""

    browser =
      cond do
        # The Android app adds this to its WebView's own name, which is
        # Chrome's (android/, Server.userAgent).
        agent =~ "JosephAndroid/" -> "Joseph app"
        agent =~ "Edg/" -> "Edge"
        agent =~ "Firefox/" -> "Firefox"
        agent =~ "Chrome/" -> "Chrome"
        agent =~ "Safari/" -> "Safari"
        true -> "Browser"
      end

    system =
      cond do
        agent =~ "iPhone" -> "iPhone"
        agent =~ "iPad" -> "iPad"
        agent =~ "Android" -> "Android"
        agent =~ "Mac OS X" -> "macOS"
        agent =~ "Windows" -> "Windows"
        agent =~ "Linux" -> "Linux"
        true -> nil
      end

    if system, do: "#{browser} on #{system}", else: browser
  end
end
