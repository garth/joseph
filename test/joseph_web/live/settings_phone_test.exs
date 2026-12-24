defmodule JosephWeb.SettingsPhoneTest do
  @moduledoc """
  The settings overlay's "This phone" section, which sets up the Android
  app's own connection (`Joseph.Phone`). The test plays the app's part
  through the Phone hook's events.
  """

  use JosephWeb.ConnCase

  import Ecto.Query, only: [from: 2]
  import Joseph.PhoneHelpers
  import JosephWeb.OverlayHelpers, only: [found?: 3, text: 3, push_to: 4]
  import Phoenix.LiveViewTest

  alias Joseph.Phone

  defp open_settings(conn) do
    {:ok, view, _html} = live(conn, ~p"/?settings=1")
    render(view)
    assert found?(view, "settings", "#settings-panel")
    view
  end

  defp has?(view, selector), do: found?(view, "settings", selector)

  defp has?(view, selector, words) do
    has?(view, selector) and text(view, "settings", selector) =~ words
  end

  # What the Phone hook, or a press of a button, sends the component.
  defp says(view, event, params \\ %{}) do
    push_to(view, "#settings-menu", event, params)
    render(view)
  end

  # A process that stands for the app's open connection.
  defp connection(key) do
    test = self()

    pid =
      spawn(fn ->
        Phone.connected(key)
        send(test, :connected)

        receive do
          :close -> Phone.disconnected(key.device_id)
        end

        send(test, :closed)
      end)

    assert_receive :connected
    pid
  end

  test "a browser is shown nothing of it", %{conn: conn} do
    view = open_settings(conn)
    assert has?(view, "#phone.hidden")
    refute has?(view, "#phone-connect")
    refute has?(view, "#phone-disconnect")
  end

  test "the section's events go to the settings, as its hook's do", %{conn: conn} do
    view = open_settings(conn)
    assert has?(view, "#phone[phx-hook='Phone'][phx-target]")
    says(view, "phone_state", %{"state" => "off"})
    assert has?(view, "#phone-connect[phx-click='phone_connect'][phx-target]")
  end

  test "the app with no key is offered the connection", %{conn: conn} do
    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "off", "device" => nil})

    refute has?(view, "#phone.hidden")
    assert has?(view, "#phone-state", "permanent notification")
    refute has?(view, "#phone-disconnect")

    says(view, "phone_connect")
    assert_push_event(view, "phone:connect", %{})
  end

  test "the app's key is enrolled for this page's device, and the app is told which key", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "off"})

    says(view, "phone_enrol", %{"public_key" => public, "app" => "0.2.0"})

    # The app is told which key was taken, and learns its device from
    # the server when it connects.
    assert_push_event(view, "phone:enrolled", %{public_key: ^public})
    assert %{connected: false, app_version: "0.2.0"} = Phone.status(device.id)
    assert has?(view, "#phone-state", "Waiting for the app to connect.")
    assert has?(view, "#phone-disconnect")
    refute has?(view, "#phone-connect")
    assert has?(view, "#device-#{device.id}-app", "app not connected")
  end

  test "what is not a key is not enrolled", %{conn: conn, device: device} do
    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "off"})
    says(view, "phone_enrol", %{"public_key" => "bm90IGEga2V5"})

    assert Phone.status(device.id) == nil
    assert has?(view, "#phone-state", "could not set the connection up")
    assert has?(view, "#phone-connect")
  end

  test "the overlay follows the app's connection as it comes and goes", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, key} = Phone.enrol(device, public)

    view = open_settings(conn)
    # Before the app has connected once it does not know its device.
    says(view, "phone_state", %{"state" => "on", "device" => nil})
    assert has?(view, "#phone-state", "Waiting for the app to connect.")

    connection = connection(key)
    says(view, "phone_state", %{"state" => "on", "device" => device.id})
    assert has?(view, "#phone-state", "Connected since")
    assert has?(view, "#phone-time")
    assert has?(view, "#device-#{device.id}-app", "app connected")

    # The page passes the broadcast on to the component.
    send(connection, :close)
    assert_receive :closed
    render(view)
    assert has?(view, "#phone-state", "Not connected at the moment")
    assert has?(view, "#device-#{device.id}-app", "app not connected")
  end

  test "disconnecting asks the app, and the key is forgotten once the app has", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "on", "device" => device.id})

    # The button only asks the app, which asks the user itself.
    says(view, "phone_disconnect")
    assert_push_event(view, "phone:disconnect", %{})
    assert Phone.status(device.id) != nil
    assert has?(view, "#phone-disconnect")

    says(view, "phone_forget")
    assert Phone.status(device.id) == nil
    assert has?(view, "#phone-connect")
    refute has?(view, "#device-#{device.id}-app")
  end

  test "a key from an earlier login is said to be stale", %{conn: conn, device: device} do
    view = open_settings(conn)

    # The app holds a key, but this device has none: it logged in anew.
    says(view, "phone_state", %{"state" => "on", "device" => Ecto.UUID.generate()})
    assert has?(view, "#phone-state", "earlier login")
    assert has?(view, "#phone-connect")

    # Or the app names another device while this one has a key.
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    says(view, "phone_state", %{"state" => "on", "device" => Ecto.UUID.generate()})
    assert has?(view, "#phone-state", "earlier login")
  end

  test "another device's app is shown in the list of devices", %{conn: conn} do
    phone = device("Joseph app on Android")
    {public, _private} = key_pair()
    {:ok, key} = Phone.enrol(phone, public)

    view = open_settings(conn)
    assert has?(view, "#device-#{phone.id}-app", "app not connected")

    connection(key)
    render(view)
    assert has?(view, "#device-#{phone.id}-app", "app connected")
  end

  test "an answer the settings do not know changes nothing", %{conn: conn} do
    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "bogus"})
    says(view, "phone_state", %{})
    assert has?(view, "#phone.hidden")

    says(view, "phone_enrol", %{})
    assert has?(view, "#phone-state", "could not set the connection up")
  end

  describe "notifications in the app" do
    # What the Notifications hook says inside the app.
    defp in_app(view), do: says(view, "push_state", %{"state" => "app"})

    test "they need the phone's connection first", %{conn: conn} do
      view = open_settings(conn)
      in_app(view)
      says(view, "phone_state", %{"state" => "off", "notifications" => true})

      assert has?(view, "#push-state", "this phone's own connection")
      refute has?(view, "#app-push-enable")
      refute has?(view, "#app-push-test")
      # None of the browser's buttons are offered in the app.
      refute has?(view, "#push-enable")
    end

    test "they are on once the phone is connected, and can be turned off and on", %{
      conn: conn,
      device: device
    } do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)

      view = open_settings(conn)
      in_app(view)

      says(view, "phone_state", %{"state" => "on", "device" => device.id, "notifications" => true})

      assert has?(view, "#push-state", "On.")
      assert has?(view, "#app-push-test[phx-target]")
      assert has?(view, "#app-push-disable[phx-target]")

      says(view, "app_push_off")
      assert Phone.status(device.id).notifications == false
      assert has?(view, "#push-state", "Off.")
      assert has?(view, "#app-push-enable", "Turn on notifications")
      refute has?(view, "#app-push-test")

      # Turning them on asks the app to see that Android allows them.
      says(view, "app_push_on")
      assert Phone.status(device.id).notifications == true
      assert_push_event(view, "phone:ask-notifications", %{})
      assert has?(view, "#push-state", "On.")
    end

    test "Android refusing them is said, with a way to ask again", %{conn: conn, device: device} do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)

      view = open_settings(conn)
      in_app(view)

      says(view, "phone_state", %{
        "state" => "on",
        "device" => device.id,
        "notifications" => false
      })

      assert has?(view, "#push-state", "Android does not let Joseph show notifications")
      assert has?(view, "#app-push-enable", "Ask Android again")
      refute has?(view, "#app-push-test")

      says(view, "phone_state", %{"state" => "on", "device" => device.id, "notifications" => true})

      assert has?(view, "#push-state", "On.")
    end

    test "a test is queued for this phone's app and no other", %{conn: conn, device: device} do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      other = device("Another phone")
      {other_public, _} = key_pair()
      {:ok, _} = Phone.enrol(other, other_public)

      view = open_settings(conn)
      in_app(view)

      says(view, "phone_state", %{"state" => "on", "device" => device.id, "notifications" => true})

      says(view, "push_test")
      assert has?(view, "#settings-status", "Sent.")

      assert [%{type: "notify", tag: "test", category: "test", url: "/?settings=1"}] =
               Phone.Outbox.pending(device.id)

      assert Phone.Outbox.pending(other.id) == []
    end
  end

  test "where the phone said adb is reached is shown, and follows a new report", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "on", "device" => device.id})
    refute has?(view, "#phone-adb")

    :ok =
      Phone.Adb.report(device.id, %{"address" => "100.64.0.5", "port" => 38_605, "kind" => "tls"})

    render(view)
    assert has?(view, "#phone-adb", "100.64.0.5:38605, by Wireless debugging")
    assert has?(view, "#phone-adb-time")
    # The list of devices says which one adb's address comes from.
    assert has?(view, "#device-#{device.id}-adb", "says where adb is on pixel")

    :ok =
      Phone.Adb.report(device.id, %{"address" => "100.64.0.5", "port" => 5555, "kind" => "tcp"})

    render(view)
    assert has?(view, "#phone-adb", "100.64.0.5:5555, a fixed port")

    :ok = Phone.Adb.report(device.id, %{"port" => nil})
    render(view)
    assert has?(view, "#phone-adb", "found no adb listening")
    refute has?(view, "#device-#{device.id}-adb")
  end

  test "what the app said of the screen lock is shown", %{conn: conn, device: device} do
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    view = open_settings(conn)
    says(view, "phone_state", %{"state" => "on", "device" => device.id})
    refute has?(view, "#phone-lock")

    :ok = Phone.set_lock(device.id, nil, true)
    render(view)
    assert has?(view, "#phone-lock", "cannot confirm an unlock")

    {unlock, _private} = key_pair()
    :ok = Phone.set_lock(device.id, unlock, true)
    render(view)
    assert has?(view, "#phone-lock", "only once Android confirms")

    :ok = Phone.set_lock(device.id, nil, false)
    render(view)
    assert has?(view, "#phone-lock", "no screen lock")
  end

  describe "letting Joseph ask where the phone is" do
    setup %{device: device} do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      :ok
    end

    defp app_says(view, device, location) do
      says(view, "phone_state", %{"state" => "on", "device" => device.id, "location" => location})
    end

    test "is off until the user turns it on, on the phone", %{conn: conn, device: device} do
      view = open_settings(conn)
      app_says(view, device, "off")

      assert has?(view, "#phone-location-state", "Off.")
      # It says where a place Joseph is given ends up, and how often.
      assert has?(
               view,
               "#phone-location-state",
               "the server keeps no record of where the phone was"
             )

      assert has?(view, "#phone-location-state", "stays in Joseph's transcript")
      assert has?(view, "#phone-location-state", "at most once a minute")
      # The weather on a locked phone reads it with no notification.
      assert has?(view, "#phone-location-state", "about the weather")
      assert has?(view, "#phone-location-state", "That shows no notification")
      refute has?(view, "#phone-location-other")
      refute has?(view, "#phone-location-off")

      # The button asks the app, which asks the user itself. Nothing is
      # turned on here.
      says(view, "phone_location_on")
      assert_push_event(view, "phone:location", %{on: true})
      assert has?(view, "#phone-location-state", "Off.")
      assert Phone.status(device.id).location == false
    end

    test "shows what the app says, and offers to stop", %{conn: conn, device: device} do
      view = open_settings(conn)

      app_says(view, device, "on")
      assert has?(view, "#phone-location-state", "On. Joseph may ask")
      assert has?(view, "#phone-location-state", "That shows no notification")
      refute has?(view, "#phone-location-on")

      app_says(view, device, "background")
      assert has?(view, "#phone-location-state", "Allow all the time")

      app_says(view, device, "permission")
      assert has?(view, "#phone-location-state", "does not let the app read the location")

      # A phone that cannot show that it was read gives no location.
      app_says(view, device, "notifications")
      assert has?(view, "#phone-location-state", "gives Joseph its location only when")
      assert has?(view, "#phone-location-state", "works with notifications blocked")
      assert has?(view, "#phone-location-off")

      says(view, "phone_location_off")
      assert_push_event(view, "phone:location", %{on: false})
    end

    test "a phone that is not the one Joseph asks says which is, and offers no switch", %{
      conn: conn,
      device: device
    } do
      # Another device's app was connected first, so it is the phone.
      first = device("Tablet in the hall")
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(first, public)

      Joseph.Repo.update_all(
        from(k in Phone.Key, where: k.device_id == ^first.id),
        set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
      )

      view = open_settings(conn)
      app_says(view, device, "off")
      assert has?(view, "#phone-location-other", "Tablet in the hall")
      refute has?(view, "#phone-location-on")
      refute has?(view, "#phone-location-state")

      # Its own switch can still be turned off.
      app_says(view, device, "on")
      assert has?(view, "#phone-location-other", "Tablet in the hall")
      assert has?(view, "#phone-location-off")
    end

    test "an app that says nothing of it, or something unknown, is shown nothing", %{
      conn: conn,
      device: device
    } do
      view = open_settings(conn)
      says(view, "phone_state", %{"state" => "on", "device" => device.id})
      refute has?(view, "#phone-location")

      app_says(view, device, "always, trust me")
      refute has?(view, "#phone-location")
    end
  end

  test "a closed overlay takes none of it", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/")
    {public, _private} = key_pair()
    says(view, "phone_enrol", %{"public_key" => public})
    assert Phone.status(device.id) == nil
  end
end
