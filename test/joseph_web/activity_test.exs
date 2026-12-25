defmodule JosephWeb.ActivityTest do
  @moduledoc """
  Whether the user counts as present, from what each page reports, and
  what the notifier does with that.
  """

  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Push.Notifier
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias JosephWeb.Presence

  setup do
    previous = Application.get_env(:joseph, :idle_window)
    Application.put_env(:joseph, :idle_window, :timer.minutes(2))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:joseph, :idle_window, previous),
        else: Application.delete_env(:joseph, :idle_window)
    end)

    stop_sessions_on_exit()
  end

  defp used(view, idle_ms \\ 0),
    do: render_hook(view, "activity", %{visible: true, idle_ms: idle_ms})

  defp hidden(view), do: render_hook(view, "activity", %{visible: false, idle_ms: nil})

  describe "activity" do
    test "a page that is open but not touched does not count", %{conn: conn} do
      assert Presence.activity() == :away

      {:ok, view, _html} = live(conn, ~p"/")
      assert Presence.activity() == :away

      # The page knows of no touch yet.
      render_hook(view, "activity", %{visible: true, idle_ms: nil})
      assert Presence.activity() == :away
    end

    test "a page on screen and touched lately counts, wherever it is", %{conn: conn} do
      session = create_session()
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
      used(view)

      assert {:active, ["session:" <> id], until} = Presence.activity()
      assert id == session.id
      assert_in_delta until, Presence.now() + :timer.minutes(2), 1_000
    end

    test "a hidden page does not count, and counts again when shown and used",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      used(view)
      assert Presence.active?()

      hidden(view)
      refute Presence.active?()

      used(view)
      assert Presence.active?()
    end

    test "a page untouched for longer than the idle window does not count", %{conn: conn} do
      {:ok, view, _html} = live(conn, other_page())
      used(view, :timer.minutes(3))
      refute Presence.active?()

      used(view, 1_000)
      assert Presence.active?()
      # The server ages the report itself: with no word from the page, it
      # runs out when its window does.
      refute Presence.active?(Presence.now() + :timer.minutes(2))
    end

    test "a page whose process ends stops counting", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      used(view)
      assert Presence.active?()

      # The test client is linked to this process and stops as its page
      # does, which would end the test too.
      Process.flag(:trap_exit, true)
      {_, _, client} = view.proxy
      Process.exit(view.pid, :kill)
      assert_receive {:EXIT, ^client, :killed}

      assert wait_until(fn -> not Presence.active?() end)
    end

    test "one page in use among several is enough", %{conn: conn} do
      {:ok, dashboard, _html} = live(conn, ~p"/")
      {:ok, memory, _html} = live(conn, other_page())
      hidden(dashboard)
      used(memory)

      assert {:active, ["other"], _} = Presence.activity()

      hidden(memory)
      assert Presence.activity() == :away
    end

    test "a report the server cannot read is ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      render_hook(view, "activity", %{visible: true, idle_ms: "soon"})
      assert Presence.activity() == :away
    end
  end

  describe "the notifier" do
    setup do
      test = self()
      deliver = fn notification, seen_in -> send(test, {:pushed, notification, seen_in}) end
      withdraw = fn target -> send(test, {:withdrawn, target}) end

      start_supervised!(
        {Notifier, name: :notifier_under_test, deliver: deliver, withdraw: withdraw}
      )

      :ok
    end

    test "takes a request's notification back when the request is decided or runs out" do
      session = create_session(%{name: "builder"})
      {:ok, first} = Sessions.append_event(session.id, permission())
      {:ok, second} = Sessions.append_event(session.id, permission())
      assert_receive {:pushed, %{tag: tag, category: "permission"}, _}
      assert tag == "permission-#{session.id}-#{first.seq}"

      {:ok, _} =
        Sessions.append_event(session.id, %{
          type: "permission_answered",
          payload: %{"request" => first.seq, "decision" => "allow"}
        })

      assert_receive {:withdrawn, {:tag, ^tag}}

      {:ok, _} =
        Sessions.append_event(session.id, %{
          type: "permission_expired",
          payload: %{"request" => second.seq, "reason" => "timeout"}
        })

      expired = "permission-#{session.id}-#{second.seq}"
      assert_receive {:withdrawn, {:tag, ^expired}}
    end

    test "takes messages' notifications back once a page in use shows the conversation", %{
      conn: conn
    } do
      # Nothing remembers across a restart, so the first look clears
      # whatever an earlier run of the server left showing.
      {:ok, settings, _html} = live(conn, other_page())
      used(settings)
      refute_receive {:withdrawn, _}, 100

      {:ok, dashboard, _html} = live(conn, ~p"/")
      used(dashboard)
      assert_receive {:withdrawn, {:category, "message"}}

      # With nothing sent since, further use of the page asks for nothing.
      used(dashboard, 10)
      refute_receive {:withdrawn, _}, 100

      # A message sent while the user was away is taken back when they
      # are back at the conversation, on whichever device.
      hidden(dashboard)
      hidden(settings)
      event(message("While you were out."))
      assert_receive {:pushed, %{body: "While you were out.", category: "message"}, _}
      refute_receive {:withdrawn, _}, 100

      used(settings)
      refute_receive {:withdrawn, _}, 100
      used(dashboard)
      assert_receive {:withdrawn, {:category, "message"}}
    end

    test "a page that is open but not in use takes nothing back", %{conn: conn} do
      {:ok, dashboard, _html} = live(conn, ~p"/")
      hidden(dashboard)
      refute_receive {:withdrawn, _}, 100
    end

    defp message(text, seq \\ System.unique_integer([:positive])) do
      %Event{
        type: "user_notified",
        session_id: Ecto.UUID.generate(),
        seq: seq,
        payload: %{"message" => text}
      }
    end

    defp event(event) do
      send(:notifier_under_test, {:session_event, event})
      handled()
    end

    # Waits until the notifier has dealt with the events sent to it so far.
    defp handled, do: :sys.get_state(:notifier_under_test)

    test "sends a message while nobody uses a page", %{conn: conn} do
      event(message("Nobody here."))
      assert_receive {:pushed, %{body: "Nobody here."}, ["dashboard"]}

      # Open, but hidden.
      {:ok, view, _html} = live(conn, ~p"/")
      hidden(view)
      event(message("Still nobody."))
      assert_receive {:pushed, %{body: "Still nobody."}, _}
    end

    test "sends a permission request while nobody uses a page" do
      session = create_session(%{name: "builder"})
      {:ok, _} = Sessions.append_event(session.id, permission())

      assert_receive {:pushed, %{title: "builder needs your decision"}, seen_in}
      assert ("session:" <> session.id) in seen_in
    end

    test "sends nothing while a page is in use", %{conn: conn} do
      session = create_session()
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
      used(view)

      event(message("Held."))
      {:ok, _} = Sessions.append_event(session.id, permission())

      refute_receive {:pushed, _, _}, 200
    end

    test "when the last page in use goes, sends what was not seen", %{conn: conn} do
      {:ok, view, _html} = live(conn, other_page())
      used(view)

      event(message("While you were on memory."))
      refute_receive {:pushed, _, _}, 100

      hidden(view)
      assert_receive {:pushed, %{body: "While you were on memory."}, ["dashboard"]}
    end

    test "sums up several held items in one catch-up", %{conn: conn} do
      session = create_session()
      {:ok, view, _html} = live(conn, other_page())
      used(view)

      event(message("One."))
      event(message("Two."))
      {:ok, _} = Sessions.append_event(session.id, permission())
      refute_receive {:pushed, _, _}, 100

      hidden(view)
      assert_receive {:pushed, notification, ["dashboard"]}
      assert notification.body == "2 new messages from Joseph, and 1 task needs your decision."
      assert notification.url == "/"
      refute_receive {:pushed, _, _}, 100
    end

    test "a message the conversation showed is not sent again", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      used(view)

      event(message("Seen on the dashboard."))
      hidden(view)
      refute_receive {:pushed, _, _}, 200
    end

    test "a message counts as seen once a page in use shows the conversation",
         %{conn: conn} do
      {:ok, memory, _html} = live(conn, other_page())
      used(memory)
      event(message("Arrived on memory."))

      {:ok, dashboard, _html} = live(conn, ~p"/")
      used(dashboard)
      hidden(memory)
      hidden(dashboard)

      refute_receive {:pushed, _, _}, 200
    end

    test "a permission request is sent at the catch-up only while it is open",
         %{conn: conn} do
      session = create_session()
      {:ok, view, _html} = live(conn, ~p"/")
      used(view)

      {:ok, open} = Sessions.append_event(session.id, permission())
      {:ok, answered} = Sessions.append_event(session.id, permission())

      {:ok, _} =
        Sessions.append_event(session.id, %{
          type: "permission_answered",
          payload: %{"request" => answered.seq, "decision" => "allow"}
        })

      # The page goes only once the notifier has held both requests back.
      # One it came to later would be sent as it arrived.
      handled()
      hidden(view)

      # Shown on the dashboard all along, and still sent, since it waits.
      assert_receive {:pushed, %{tag: tag}, _}
      assert tag == "permission-#{session.id}-#{open.seq}"
      refute_receive {:pushed, _, _}, 100
    end

    test "a page that runs out of its idle window sends the catch-up", %{conn: conn} do
      Application.put_env(:joseph, :idle_window, 300)
      {:ok, view, _html} = live(conn, other_page())
      used(view)

      event(message("Nobody touched it."))
      refute_receive {:pushed, _, _}, 100
      assert_receive {:pushed, %{body: "Nobody touched it."}, _}, 1_000
    end

    test "sends when the pages it knew of are lost", %{conn: conn, device: device} do
      {:ok, view, _html} = live(conn, ~p"/")
      used(view)
      assert Presence.active?()

      # What a restart of the tracker leaves: no entries until the pages
      # connect again.
      :ok = Presence.untrack(view.pid, Presence.topic(), device.id)
      assert wait_until(fn -> Presence.activity() == :away end)

      event(message("Sent anyway."))
      assert_receive {:pushed, %{body: "Sent anyway."}, _}
    end
  end

  defp permission do
    %{type: "permission_requested", payload: %{"tool_name" => "Bash", "input" => %{}}}
  end

  defp wait_until(fun, attempts \\ 250) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end
end
