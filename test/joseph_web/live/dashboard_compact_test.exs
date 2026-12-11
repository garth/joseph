defmodule JosephWeb.DashboardCompactTest do
  @moduledoc """
  The compact button in the conversation's header, the line that says
  Joseph is compacting, and the marker where the conversation was
  compacted.
  """

  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers, only: [create_session: 1]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions

  setup do
    Fake.observe()
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    assert_receive {:harness, :start, _, _}
    %{session: session}
  end

  test "sits beside the reset, with a name, a title and a confirmation", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "button#compact-conversation[aria-label='Compact conversation'][data-confirm]" <>
               ":not([aria-disabled])"
           )

    assert view |> element("#compact-conversation") |> render() =~ "faster and cheaper"
    assert has_element?(view, "#compact-conversation + #new-conversation")
  end

  # Second review: the command typed in was shown and read out as a
  # compaction under way, though the harness might turn it down.
  test "compacts Joseph's conversation once the harness says so, and marks where", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#compact-conversation") |> render_click()
    assert_receive {:harness, :compact, _, _}

    assert has_element?(view, "#coordinator-busy", "Waiting to compact")
    assert has_element?(view, "#compact-conversation[aria-disabled='true']")
    refute has_element?(view, "#compact-status", "Compacting")

    :ok = Sessions.signal(session.id, "compacting", %{"trigger" => "manual"})

    assert has_element?(view, "#coordinator-busy", "Compacting")
    assert has_element?(view, "#compact-status[role='status']", "Compacting the conversation.")

    :ok = Sessions.signal(session.id, "compacted", %{"trigger" => "manual"})

    refute has_element?(view, "#coordinator-busy")
    assert has_element?(view, "#messages [data-marker='compacted']", "Conversation compacted")
    assert has_element?(view, "#compact-conversation:not([aria-disabled])")
    # Read out to someone who stayed on the button.
    assert has_element?(view, "#compact-status", "Conversation compacted.")
  end

  test "names the conversation it was drawn for, and compacts no other", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#compact-conversation[phx-value-session='#{session.id}']")

    # Another device reset the conversation after this page drew the
    # button.
    view |> element("#compact-conversation") |> render_click(%{"session" => Ecto.UUID.generate()})
    assert render(view) =~ "reset on another device"
    refute_receive {:harness, :compact, _, _}, 50
  end

  test "a compaction started from a filtered view is seen to end", %{conn: conn, session: session} do
    task = create_session(%{name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    view |> element("#compact-conversation") |> render_click()
    assert_receive {:harness, :compact, _, _}
    :ok = Sessions.signal(session.id, "compacting", %{"trigger" => "manual"})
    :ok = Sessions.signal(session.id, "compacted", %{"trigger" => "manual"})

    assert has_element?(view, "#messages [data-marker='compacted']", "Conversation compacted")
  end

  test "a conversation that began before the server could compact says to reset", %{
    conn: conn
  } do
    {:ok, _} = Coordinator.restart()
    old = Sessions.coordinator()
    assert_receive {:harness, :start, _, _}

    # As the server before this one would have written it.
    Joseph.Repo.update_all(
      from(e in Joseph.Sessions.Event,
        where: e.session_id == ^old.id and e.type == "harness_started"
      ),
      set: [payload: %{}]
    )

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#compact-conversation[aria-disabled='true'][title*='Reset the conversation']"
           )

    view |> element("#compact-conversation") |> render_click()
    refute_receive {:harness, :compact, _, _}, 50
  end

  test "while Joseph works, waits for the turn to end", %{conn: conn, session: session} do
    {:ok, _} = Coordinator.send_message("Busy yourself")
    assert_receive {:harness, :send, _, "Busy yourself"}
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#compact-conversation") |> render_click()
    refute_receive {:harness, :compact, _, _}, 50
    assert has_element?(view, "#coordinator-busy", "Working, then compacting")

    # Pressed again, it says why nothing more happens.
    view |> element("#compact-conversation") |> render_click()
    assert render(view) =~ "when it finishes"

    :ok = Sessions.signal(session.id, "turn_ended")
    assert_receive {:harness, :compact, _, _}
    assert has_element?(view, "#coordinator-busy", "Waiting to compact")
  end

  # Second review: the busy line followed Joseph's status alone, so it
  # went when a `Stop` came while the harness compacted.
  test "shows the compaction under way whatever Joseph's status", %{conn: conn, session: session} do
    {:ok, _} = Coordinator.send_message("Busy yourself")
    assert_receive {:harness, :send, _, "Busy yourself"}
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#compact-conversation") |> render_click()
    :ok = Sessions.signal(session.id, "turn_ended")
    assert_receive {:harness, :compact, _, _}
    :ok = Sessions.signal(session.id, "compacting", %{"trigger" => "manual"})

    assert Sessions.get_session(session.id).status == "idle"
    assert has_element?(view, "#coordinator-busy", "Compacting")
    assert has_element?(view, "#compact-conversation[aria-disabled='true']")

    # A turn someone starts in the terminal meanwhile.
    :ok = Sessions.signal(session.id, "turn_started")
    assert has_element?(view, "#coordinator-busy", "Compacting")
  end

  # Second review: when the agent went, the change of status took the
  # conversation off the page before the compaction's failure arrived.
  test "a compaction ended by the agent going away is shown", %{conn: conn, session: session} do
    {:ok, _} = Coordinator.send_message("Busy yourself")
    assert_receive {:harness, :send, _, "Busy yourself"}
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#compact-conversation") |> render_click()

    Fake.exited(true)
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    Kernel.send(pid, :check_agent)
    Sessions.pending_permissions(session.id)
    assert Sessions.get_session(session.id).status == "failed"

    assert has_element?(view, "#messages [data-marker='compact_failed']", "interrupted")
    assert has_element?(view, "#compact-status", "Compacting was interrupted.")
  end

  test "a compaction that did not happen is shown with the reason", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#compact-conversation") |> render_click()

    Fake.refuses_compact("Not enough messages to compact.")
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    Kernel.send(pid, :check_agent)
    Sessions.pending_permissions(session.id)

    assert has_element?(
             view,
             "#messages [data-marker='compact_failed']",
             "Not enough messages to compact."
           )

    refute has_element?(view, "#coordinator-busy")

    assert has_element?(
             view,
             "#compact-status",
             "The conversation was not compacted: Not enough messages to compact."
           )
  end

  test "a harness that cannot compact says so when the button is pressed", %{
    conn: conn,
    session: session
  } do
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "bare", Joseph.Harness.Bare))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

    {:ok, _} = Sessions.cancel(session.id)

    {:ok, bare} =
      Sessions.create_session(%{kind: "coordinator", name: "coordinator", harness: "bare"})

    {:ok, _} = Sessions.set_status(bare.id, "starting")
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#compact-conversation[aria-disabled='true'][title*='cannot compact']"
           )

    refute has_element?(view, "#compact-conversation[data-confirm]")

    view |> element("#compact-conversation") |> render_click()
    assert render(view) =~ "The bare harness cannot compact a conversation."
    refute_receive {:harness, :compact, _, _}, 50
  end
end
