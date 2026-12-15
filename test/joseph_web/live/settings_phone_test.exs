defmodule JosephWeb.SettingsPhoneTest do
  @moduledoc """
  The settings page's "This phone" section, which sets up the Android
  app's own connection (`Joseph.Phone`). The test plays the app's part
  through the Phone hook's events.
  """

  use JosephWeb.ConnCase

  import Joseph.PhoneHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Phone

  defp says(view, event, params), do: view |> element("#phone") |> render_hook(event, params)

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
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#phone.hidden")
    refute has_element?(view, "#phone-connect")
    refute has_element?(view, "#phone-disconnect")
  end

  test "the app with no key is offered the connection", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    says(view, "phone_state", %{"state" => "off", "device" => nil})

    refute has_element?(view, "#phone.hidden")
    assert has_element?(view, "#phone-state", "permanent notification")
    refute has_element?(view, "#phone-disconnect")

    view |> element("#phone-connect") |> render_click()
    assert_push_event(view, "phone:connect", %{})
  end

  test "the app's key is enrolled for this page's device, and the app is told", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, view, _html} = live(conn, ~p"/settings")
    says(view, "phone_state", %{"state" => "off"})

    says(view, "phone_enrol", %{"public_key" => public, "app" => "0.2.0"})

    # The app is told which key was taken, and learns its device from
    # the server when it connects.
    assert_push_event(view, "phone:enrolled", %{public_key: ^public})
    assert %{connected: false, app_version: "0.2.0"} = Phone.status(device.id)
    assert has_element?(view, "#phone-state", "Waiting for the app to connect.")
    assert has_element?(view, "#phone-disconnect")
    refute has_element?(view, "#phone-connect")
    assert has_element?(view, "#device-#{device.id}-app", "app not connected")
  end

  test "what is not a key is not enrolled", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    says(view, "phone_state", %{"state" => "off"})
    says(view, "phone_enrol", %{"public_key" => "bm90IGEga2V5"})

    assert Phone.status(device.id) == nil
    assert has_element?(view, "#phone-state", "could not set the connection up")
    assert has_element?(view, "#phone-connect")
  end

  test "the page follows the app's connection as it comes and goes", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, key} = Phone.enrol(device, public)

    {:ok, view, _html} = live(conn, ~p"/settings")
    # Before the app has connected once it does not know its device.
    says(view, "phone_state", %{"state" => "on", "device" => nil})
    assert has_element?(view, "#phone-state", "Waiting for the app to connect.")

    connection = connection(key)
    says(view, "phone_state", %{"state" => "on", "device" => device.id})
    assert render(view) =~ "Connected since"
    assert has_element?(view, "#phone-time")
    assert has_element?(view, "#device-#{device.id}-app", "app connected")

    send(connection, :close)
    assert_receive :closed
    assert render(view) =~ "Not connected at the moment"
    assert has_element?(view, "#device-#{device.id}-app", "app not connected")
  end

  test "disconnecting asks the app, and the key is forgotten once the app has", %{
    conn: conn,
    device: device
  } do
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    {:ok, view, _html} = live(conn, ~p"/settings")
    says(view, "phone_state", %{"state" => "on", "device" => device.id})

    # The button only asks the app, which asks the user itself.
    view |> element("#phone-disconnect") |> render_click()
    assert_push_event(view, "phone:disconnect", %{})
    assert Phone.status(device.id) != nil
    assert has_element?(view, "#phone-disconnect")

    says(view, "phone_forget", %{})
    assert Phone.status(device.id) == nil
    assert has_element?(view, "#phone-connect")
    refute has_element?(view, "#device-#{device.id}-app")
  end

  test "a key from an earlier login is said to be stale", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    # The app holds a key, but this device has none: it logged in anew.
    says(view, "phone_state", %{"state" => "on", "device" => Ecto.UUID.generate()})
    assert has_element?(view, "#phone-state", "earlier login")
    assert has_element?(view, "#phone-connect")

    # Or the app names another device while this one has a key.
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    says(view, "phone_state", %{"state" => "on", "device" => Ecto.UUID.generate()})
    assert has_element?(view, "#phone-state", "earlier login")
  end

  test "another device's app is shown in the list of devices", %{conn: conn} do
    phone = device("Joseph app on Android")
    {public, _private} = key_pair()
    {:ok, key} = Phone.enrol(phone, public)

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#device-#{phone.id}-app", "app not connected")

    connection(key)
    assert render(view) =~ "app connected"
    assert has_element?(view, "#device-#{phone.id}-app", "app connected")
  end

  test "an answer the page does not know changes nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    says(view, "phone_state", %{"state" => "bogus"})
    says(view, "phone_state", %{})
    assert has_element?(view, "#phone.hidden")

    says(view, "phone_enrol", %{})
    assert has_element?(view, "#phone-state", "could not set the connection up")
  end
end
