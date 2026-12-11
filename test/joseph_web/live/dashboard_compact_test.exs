defmodule JosephWeb.DashboardCompactTest do
  @moduledoc """
  The compact button in the conversation's header, the line that says
  Joseph is compacting, and the marker where the conversation was
  compacted.
  """

  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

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

  test "compacts Joseph's conversation and marks where", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#compact-conversation") |> render_click()
    assert_receive {:harness, :compact, _, _}

    assert has_element?(view, "#coordinator-busy", "Compacting")
    assert has_element?(view, "#compact-conversation[aria-disabled='true']")

    :ok = Sessions.signal(session.id, "compacted", %{"trigger" => "manual"})

    refute has_element?(view, "#coordinator-busy")
    assert has_element?(view, "#messages [data-marker='compacted']", "Conversation compacted")
    assert has_element?(view, "#compact-conversation:not([aria-disabled])")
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
    assert has_element?(view, "#coordinator-busy", "Compacting")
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
