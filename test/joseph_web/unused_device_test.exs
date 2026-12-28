defmodule JosephWeb.UnusedDeviceTest do
  # A browser that was not used for 30 days, with the cookie it had. The
  # connections that stay open are in the tests of each: the editor's
  # websocket, the terminal, dictation and the app.
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog
  import Joseph.DeviceHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Auth

  @pages ["/", "/files/none/x", "/uploads/none/x", "/code/none", "/dashboard/live/home"]

  defp recheck_every(ms) do
    Application.put_env(:joseph, JosephWeb.Auth, recheck: ms)
    on_exit(fn -> Application.delete_env(:joseph, JosephWeb.Auth) end)
  end

  test "every page sends it to log in, and none of them brings it back", %{
    conn: conn,
    device: device
  } do
    then = unused(device)

    for page <- @pages do
      assert conn |> get(page) |> redirected_to() == "/login", page
    end

    assert conn |> get("/widgets/none/images/x.png") |> redirected_to() == "/login"
    assert last_used(device) == then
  end

  test "a day short of that it is let in, and has 30 days again", %{conn: conn, device: device} do
    almost_unused(device)
    assert conn |> get("/") |> html_response(200)
    assert just_used?(device)
  end

  test "the editor refuses it", %{conn: conn, device: device} do
    Joseph.EditorUpstream.start()
    conn = put_req_header(conn, "sec-fetch-site", "same-origin")

    almost_unused(device)
    assert conn |> get("/vscode/static/x.js") |> response(200)
    assert_received {:editor_request, _}

    unused(device)
    assert conn |> get("/vscode/static/x.js") |> response(401)
    refute_received {:editor_request, _}
  end

  test "it cannot open a page's live connection", %{conn: conn, device: device} do
    page = get(conn, "/")
    unused(device)
    assert {:error, {:redirect, %{to: "/login"}}} = live(page)
  end

  # The page was once let in all the same, until its next look.
  test "a device logged out as its page connects is sent to log in", %{
    conn: conn,
    device: device
  } do
    page = get(conn, "/")
    name = "unused-device-test-#{device.id}"
    on_exit(fn -> :telemetry.detach(name) end)

    # Between the page's look at its cookie and its check-in.
    :telemetry.attach(
      name,
      [:joseph, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if query =~ ~r/\ASELECT .* FROM "devices" .*"token_hash" = / do
          :telemetry.detach(name)
          unused(device)
        end
      end,
      nil
    )

    assert {:error, {:redirect, %{to: "/login"}}} = live(page)
  end

  test "it can log in again, as a new device", %{conn: conn, device: device} do
    unused(device)
    assert conn |> get("/login") |> html_response(200)

    "/login/link/" <> token = URI.parse(Auth.create_login_link().url).path
    conn = post(conn, ~p"/login/link", login: %{token: token})
    assert redirected_to(conn) == "/"
    assert [%{id: id}] = Auth.list_devices()
    assert id != device.id
  end

  # A page that lost its connection comes back without a request, and may
  # be gone again before its first look at the device.
  test "a page that connects is use of the device", %{conn: conn, device: device} do
    page = get(conn, "/")
    almost_unused(device)
    {:ok, _view, _html} = live(page)
    assert just_used?(device)
  end

  test "a page that stays open is use of the device", %{conn: conn, device: device} do
    recheck_every(30)
    {:ok, view, _html} = live(conn, "/")

    almost_unused(device)
    wait_until(fn -> just_used?(device) end)
    assert render(view) =~ "Joseph"
  end

  test "an open page of a device that is logged out is sent to log in, and is no use of it", %{
    conn: conn,
    device: device
  } do
    recheck_every(30)
    {:ok, view, _html} = live(conn, "/")

    then = unused(device)
    assert_redirect(view, "/login", 2_000)
    assert last_used(device) == then
  end

  test "revoking it closes what it had open and restarts the editor", %{device: device} do
    Joseph.EditorUpstream.start()
    JosephWeb.Endpoint.subscribe(Auth.live_socket_id(device.id))
    unused(device)
    "/login/link/" <> token = URI.parse(Auth.create_login_link().url).path
    {:ok, _device, _token} = Auth.redeem_login_link(token, "Another")

    capture_log(fn -> assert Auth.revoke_unused() == 1 end)
    assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    assert Joseph.Editor.Guard.held?()
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end
end
