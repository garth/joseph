defmodule JosephWeb.SettingsLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Auth

  defp submit(view, params) do
    view |> form("#password-form", password: params) |> render_submit()
  end

  test "a browser that logged in with a link sets a password without giving one",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#password-state", "No password is set")
    refute has_element?(view, "#password-current")

    submit(view, %{password: "short", confirmation: "short"})
    assert has_element?(view, "#password-error", "at least 10 characters")

    submit(view, %{password: "correct horse battery", confirmation: "correct horse"})
    assert has_element?(view, "#password-error", "not the same")
    refute Auth.password_set?()

    submit(view, %{password: "correct horse battery", confirmation: "correct horse battery"})
    assert has_element?(view, "#password-state", "A password is set")
    assert Auth.password_valid?("correct horse battery")

    # It logged in with a link, so it can still change it freely.
    refute has_element?(view, "#password-current")
  end

  test "a browser that logged in with the password has to give it again", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#password-current")

    submit(view, %{
      current: "wrong",
      password: "another password",
      confirmation: "another password"
    })

    assert has_element?(view, "#password-error", "current password is not right")
    assert Auth.password_valid?("correct horse battery")

    submit(view, %{
      current: "correct horse battery",
      password: "another password",
      confirmation: "another password"
    })

    assert Auth.password_valid?("another password")
  end

  test "the password can be removed", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")
    {:ok, view, _html} = live(conn, ~p"/settings")

    view |> form("#password-form") |> render_submit(%{remove: "true"})

    refute Auth.password_set?()
    assert has_element?(view, "#password-state", "No password is set")
    refute has_element?(view, "#password-remove")
  end

  test "notifications follow what the browser reports", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#notifications[phx-hook=Notifications]")
    refute has_element?(view, "#push-enable")

    render_hook(view, "push_state", %{state: "insecure"})
    assert has_element?(view, "#push-state", "HTTPS")
    refute has_element?(view, "#push-enable")

    render_hook(view, "push_state", %{state: "off"})
    view |> element("#push-enable") |> render_click()
    assert_push_event view, "push:enable", %{key: key}
    assert key == Joseph.Push.public_key()

    {public, _private} = Joseph.Push.Message.generate_key()

    render_hook(view, "push_subscribed", %{
      endpoint: "https://push.example/abc",
      keys: %{
        p256dh: Joseph.Push.Message.b64(public),
        auth: Joseph.Push.Message.b64(:crypto.strong_rand_bytes(16))
      }
    })

    assert Joseph.Push.subscribed?(device)
    assert has_element?(view, "#push-test")

    Req.Test.stub(Joseph.Push, &Plug.Conn.send_resp(&1, 201, ""))
    Req.Test.allow(Joseph.Push, self(), view.pid)
    view |> element("#push-test") |> render_click()
    assert render(view) =~ "Sent."

    view |> element("#push-disable") |> render_click()
    assert_push_event view, "push:disable", %{}
    render_hook(view, "push_unsubscribed", %{})
    refute Joseph.Push.subscribed?(device)
    assert has_element?(view, "#push-enable")
  end

  test "lists the logged-in browsers and logs another one out", %{conn: conn, device: device} do
    {_other_conn, other} = log_in(build_conn())
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(view, "#device-#{device.id}", "this browser")
    refute has_element?(view, "#revoke-#{device.id}")
    # Logging out this browser is here, and nowhere in the page header.
    assert has_element?(
             view,
             ~s(#device-#{device.id} a#logout[href="/logout"][data-method="delete"])
           )

    refute has_element?(view, "#nav-logout")
    assert has_element?(view, ~s(a#nav-settings[href="/settings"]))
    assert has_element?(view, ~s(a#nav-home[href="/"]))

    view |> element("#revoke-#{other.id}") |> render_click()

    refute has_element?(view, "#device-#{other.id}")
    assert [%{id: id}] = Auth.list_devices()
    assert id == device.id
  end

  test "actions record the device that made them", %{conn: conn, device: device} do
    {:ok, coordinator} = Joseph.Coordinator.ensure_started()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#message-form", message: %{body: "hello"}) |> render_submit()

    assert [%{device: device_id}] = Joseph.Sessions.list_inputs(coordinator.id)
    assert device_id == device.id
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/settings")
  end
end
