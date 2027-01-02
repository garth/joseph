defmodule JosephWeb.PresenceTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Push
  alias Joseph.Push.{Message, Notifier}
  alias JosephWeb.Presence

  setup %{device: device} do
    {public, _private} = Message.generate_key()

    :ok =
      Push.subscribe(device, %{
        "endpoint" => "https://push.example/abc",
        "keys" => %{
          "p256dh" => Message.b64(public),
          "auth" => Message.b64(:crypto.strong_rand_bytes(16))
        }
      })

    Req.Test.stub(Push, &Plug.Conn.send_resp(&1, 201, ""))
    :ok
  end

  defp hidden(view), do: render_hook(view, "visibility", %{visible: false})
  defp shown(view), do: render_hook(view, "visibility", %{visible: true})

  test "a page tracks its device and what it shows", %{conn: conn, device: device} do
    refute Presence.looking_at?(device.id, ["dashboard"])

    {:ok, view, _html} = live(conn, ~p"/")
    assert Presence.looking_at?(device.id, ["dashboard"])
    refute Presence.looking_at?(device.id, ["other"])

    hidden(view)
    refute Presence.looking_at?(device.id, ["dashboard"])

    shown(view)
    assert Presence.looking_at?(device.id, ["dashboard"])
  end

  test "the hooks that report on a page have empty elements of their own", %{conn: conn} do
    # LiveView locks a hook's element while one of its events waits for the
    # reply, and keeps the server's changes to that element until then. The
    # Visibility hook was on the whole page (`#app`), so a report that got
    # no reply, because the connection was lost, left LiveView with an old
    # copy of the page, which a later reply wrote over the new one.
    {:ok, view, html} = live(conn, ~p"/")
    page = LazyHTML.from_fragment(html)

    for {id, hook} <- [
          {"visibility", "Visibility"},
          {"activity", "Activity"},
          {"push-claim", "PushClaim"}
        ] do
      assert has_element?(view, "##{id}[phx-hook='#{hook}'][hidden]")
      assert page |> LazyHTML.query("##{id} > *") |> Enum.empty?()
      assert page |> LazyHTML.query("##{id}") |> LazyHTML.text() |> String.trim() == ""
    end

    refute has_element?(view, "#app[phx-hook]")
  end

  test "a session page is its own view", %{conn: conn, device: device} do
    session = Joseph.SessionHelpers.create_session()
    {:ok, _view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert Presence.looking_at?(device.id, ["session:" <> session.id])
    refute Presence.looking_at?(device.id, ["dashboard"])
    refute Presence.looking_at?(device.id, ["session:" <> Ecto.UUID.generate()])
  end

  test "a device looking at the chat is not notified of a message in it", %{conn: conn} do
    message = %{title: "Joseph", body: "Done."}
    assert Push.notify(message, seen_in: ["dashboard"]) == 1

    {:ok, view, _html} = live(conn, ~p"/")
    assert Push.notify(message, seen_in: ["dashboard"]) == 0

    # With the page hidden, or another page open, the notification goes.
    hidden(view)
    assert Push.notify(message, seen_in: ["dashboard"]) == 1

    shown(view)
    {:ok, _memory, _html} = live(conn, other_page())
    assert Push.notify(message, seen_in: ["dashboard"]) == 0
    assert Push.notify(message, seen_in: ["session:x"]) == 1
    assert Push.notify(message) == 1
  end

  test "a device stops counting as looking when its page goes", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert Presence.looking_at?(device.id, ["dashboard"])

    ref = Process.monitor(view.pid)
    Process.exit(view.pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}

    assert wait_until(fn -> not Presence.looking_at?(device.id, ["dashboard"]) end)
  end

  test "each kind of notification names where it can already be seen" do
    assert Notifier.seen_in(%{type: "user_notified", session_id: "c"}) == ["dashboard"]

    assert Notifier.seen_in(%{type: "permission_requested", session_id: "s"}) ==
             ["dashboard", "session:s"]

    assert Notifier.seen_in(%{type: "progress", session_id: "s"}) == []
  end

  defp wait_until(fun, attempts \\ 250) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end
end
