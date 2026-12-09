defmodule JosephWeb.DashboardDraftsTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Drafts
  alias Joseph.Sessions

  setup do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    {:ok, session: session}
  end

  # The browser sends these two events from the message box, with the text
  # that is in it.
  defp stash(view, body), do: render_hook(view, "stash_draft", %{body: body})

  defp take(view, id, current),
    do: render_hook(view, "take_draft", %{id: id, current: current})

  test "the box has a button that stashes the draft, off until there is text", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    # The button is beside the box, where the server leaves it alone and
    # the browser switches it on.
    assert has_element?(
             view,
             "#message-form [phx-update=ignore] > button#draft-stash[type=button][disabled]" <>
               "[data-stash][aria-label='Stash draft'][title='Stash draft (Ctrl+S)']"
           )

    # With nothing stashed there is no list to open.
    refute has_element?(view, "#drafts-open")
    refute has_element?(view, "#drafts-list")
  end

  test "stashing adds to the count and tells the browser to clear the box", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    stash(view, "A half-written thought")
    assert_reply view, %{ok: true}

    assert has_element?(view, "#drafts-count", "1")
    assert has_element?(view, "button#drafts-open[aria-label='Stashed drafts, 1']")
    assert has_element?(view, "#drafts-status[role=status]", "Draft stashed. 1 draft stashed.")

    stash(view, "Another")
    assert_reply view, %{ok: true}
    assert has_element?(view, "#drafts-count", "2")
    assert has_element?(view, "#drafts-status", "2 drafts stashed.")

    assert [%{body: "Another"}, %{body: "A half-written thought"}] = Drafts.list()
  end

  test "white space is not stashed, and the box keeps it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    stash(view, " \n ")
    assert_reply view, %{ok: false}

    refute has_element?(view, "#drafts-open")
    assert Drafts.list() == []
  end

  test "the list shows the drafts, newest first, and closes again", %{conn: conn} do
    {:ok, older} = Drafts.stash("The older one\nwith a second line")
    {:ok, newer} = Drafts.stash("The newer one")
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#drafts-open[aria-expanded=false][aria-controls=drafts-list]")
    refute has_element?(view, "#drafts-list")

    view |> element("#drafts-open") |> render_click()

    assert has_element?(view, "#drafts-open[aria-expanded=true]")
    assert has_element?(view, "#drafts-list[aria-label='Stashed drafts']")
    assert has_element?(view, "#draft-#{older.id}-take", ~r/The older one\s+with a second line/)
    assert has_element?(view, "#draft-#{newer.id}-take", "The newer one")
    assert has_element?(view, "time#draft-#{newer.id}-at[datetime]")

    assert has_element?(
             view,
             "#drafts-list li:first-child#draft-#{newer.id} + li#draft-#{older.id}"
           )

    # Escape closes it and sends the focus back to the button.
    view |> element("#drafts-list") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "#drafts-list")
    assert_push_event view, "composer:focus", %{to: "#drafts-open"}

    # So does a click anywhere else, which leaves the focus where it went.
    view |> element("#drafts-open") |> render_click()
    assert has_element?(view, "#drafts-list")
    render_hook(view, "close_drafts", %{})
    refute has_element?(view, "#drafts-list")
    refute_push_event view, "composer:focus", %{}, 50
  end

  test "taking a draft gives the browser its text and removes it", %{conn: conn} do
    body = "  Line one\n\nLine three\n"
    {:ok, draft} = Drafts.stash(body)
    {:ok, other} = Drafts.stash("Stays")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()

    take(view, draft.id, "")
    assert_reply view, %{body: ^body, swapped: false}

    assert has_element?(view, "#drafts-count", "1")
    refute has_element?(view, "#drafts-list")
    assert has_element?(view, "#drafts-status", "Draft restored. 1 draft stashed.")
    assert [%{id: id}] = Drafts.list()
    assert id == other.id
  end

  test "taking the last draft takes the button away", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Only one")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()

    take(view, draft.id, "")
    assert_reply view, %{body: "Only one"}

    refute has_element?(view, "#drafts-open")
    assert has_element?(view, "#drafts-status", "Draft restored. No drafts stashed.")
  end

  test "taking a draft while the box has text swaps the two", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Stashed earlier")
    {:ok, view, _html} = live(conn, ~p"/")

    take(view, draft.id, "Being typed\nright now")
    assert_reply view, %{body: "Stashed earlier", swapped: true}

    assert [%{body: "Being typed\nright now"}] = Drafts.list()
    assert has_element?(view, "#drafts-count", "1")
    assert has_element?(view, "#drafts-status", "What you were typing is now stashed.")
  end

  test "a draft taken elsewhere leaves the box and its text alone", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Taken on the phone")
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, _body, nil} = Drafts.take(draft.id)

    take(view, draft.id, "Being typed")
    assert_reply view, %{body: nil}

    assert Drafts.list() == []
    refute has_element?(view, "#drafts-open")
  end

  test "deleting a draft takes two presses", %{conn: conn} do
    {:ok, draft} = Drafts.stash("To delete")
    {:ok, other} = Drafts.stash("To keep")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()

    assert has_element?(view, "button#draft-#{draft.id}-delete[aria-label='Delete this draft']")
    refute has_element?(view, "#draft-#{draft.id}-delete-confirm")

    # The first press only asks.
    view |> element("#draft-#{draft.id}-delete") |> render_click()
    assert length(Drafts.list()) == 2
    assert has_element?(view, "#draft-#{draft.id}-delete-confirm", "Delete")
    refute has_element?(view, "#draft-#{other.id}-delete-confirm")

    # Backing out keeps it.
    view |> element("#draft-#{draft.id}-delete-cancel") |> render_click()
    assert length(Drafts.list()) == 2
    assert has_element?(view, "#draft-#{draft.id}-delete")

    view |> element("#draft-#{draft.id}-delete") |> render_click()
    view |> element("#draft-#{draft.id}-delete-confirm") |> render_click()

    assert [%{id: id}] = Drafts.list()
    assert id == other.id
    refute has_element?(view, "#draft-#{draft.id}")
    assert has_element?(view, "#drafts-list")
    assert has_element?(view, "#drafts-count", "1")
  end

  test "a delete that was not asked about deletes nothing", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Still here")
    {:ok, view, _html} = live(conn, ~p"/")

    render_hook(view, "delete_draft", %{id: draft.id})
    assert [%{body: "Still here"}] = Drafts.list()
  end

  test "drafts are there after a reload and on another device", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    stash(view, "Kept\nacross a reload")
    assert_reply view, %{ok: true}

    {:ok, again, _html} = live(conn, ~p"/")
    assert has_element?(again, "#drafts-count", "1")
    again |> element("#drafts-open") |> render_click()
    assert has_element?(again, "#drafts-list button", ~r/Kept\s+across a reload/)

    {phone, _device} = log_in(build_conn())
    {:ok, phone_view, _html} = live(phone, ~p"/")
    assert has_element?(phone_view, "#drafts-count", "1")

    # A draft stashed on one device shows on the other without a reload.
    stash(phone_view, "From the phone")
    assert_reply phone_view, %{ok: true}
    assert has_element?(again, "#drafts-count", "2")
  end

  test "drafts stay when the conversation is reset", %{conn: conn} do
    {:ok, _draft} = Drafts.stash("Outlives the conversation")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#new-conversation") |> render_click()

    assert has_element?(view, "#drafts-count", "1")
  end

  test "the box keeps its text in the browser", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "textarea#message-body[data-keep]")
  end
end
