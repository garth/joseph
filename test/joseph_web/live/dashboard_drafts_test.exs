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

  # The browser sends these two events from the message box. A stash
  # carries the text of the box, and a take says whether the box is empty.
  defp stash(view, body), do: render_hook(view, "stash_draft", %{body: body})

  defp take(view, id, empty? \\ true),
    do: render_hook(view, "take_draft", %{id: id, empty: empty?})

  test "with nothing stashed, the only button is the one that stashes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    # The box is the browser's, and the button is beside it inside the
    # same outline, after the attach button, where the server can draw the
    # count. The style sheet shows it only while the box is marked as
    # holding text, so an empty box with nothing stashed has no button at all.
    assert has_element?(
             view,
             "#message-box > #message-composer[phx-update=ignore] + #attach-files + #drafts"
           )

    assert has_element?(
             view,
             "#drafts > button#draft-stash[type=button][data-stash]" <>
               "[aria-label='Stash draft'][title='Stash draft (Ctrl+S)']"
           )

    # Nothing is stashed, so there is no count and no list to open, and the
    # place is marked empty: while the box is empty too, the style sheet
    # takes the place away and the attach button sits at the end.
    assert has_element?(view, "#drafts[data-empty]")
    refute has_element?(view, "#draft-stash-count")
    refute has_element?(view, "#drafts-open")
    refute has_element?(view, "#drafts-list")
  end

  test "with drafts stashed there are two buttons in one place, for the browser to choose from",
       %{conn: conn} do
    {:ok, _draft} = Drafts.stash("One")
    {:ok, _draft} = Drafts.stash("Two")
    {:ok, view, _html} = live(conn, ~p"/")

    # Shown while the box has text.
    assert has_element?(view, "#drafts > button#draft-stash[aria-label='Stash draft, 2 stashed']")
    assert has_element?(view, "#draft-stash-count[aria-hidden=true]", "2")

    # Shown while the box is empty.
    assert has_element?(
             view,
             "#drafts > button#drafts-open[data-restore][aria-label='Restore a draft, 2 stashed']" <>
               "[title='Restore a stashed draft']"
           )

    assert has_element?(view, "#drafts-count[aria-hidden=true]", "2")
    refute has_element?(view, "#drafts[data-empty]")

    # They are the only two, and they look alike but for the icon.
    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#drafts > button")
           |> Enum.count() == 2

    assert has_element?(view, "#draft-stash svg[data-icon=archive-box-plus]")
    assert has_element?(view, "#drafts-open .hero-archive-box-solid")
  end

  test "stashing adds to the count and tells the browser to clear the box", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    stash(view, "A half-written thought")
    assert_reply view, %{ok: true}

    assert has_element?(view, "#drafts-count", "1")
    assert has_element?(view, "#draft-stash-count", "1")
    assert has_element?(view, "button#drafts-open[aria-label='Restore a draft, 1 stashed']")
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

    take(view, draft.id)
    assert_reply view, %{body: ^body}

    assert has_element?(view, "#drafts-count", "1")
    refute has_element?(view, "#drafts-list")
    assert has_element?(view, "#drafts-status", "Draft restored. 1 draft stashed.")
    assert [%{id: id}] = Drafts.list()
    assert id == other.id
  end

  test "taking the last draft leaves only the button that stashes", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Only one")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()

    take(view, draft.id)
    assert_reply view, %{body: "Only one"}

    refute has_element?(view, "#drafts-open")
    assert has_element?(view, "#draft-stash[aria-label='Stash draft']")
    refute has_element?(view, "#draft-stash-count")
    assert has_element?(view, "#drafts[data-empty]")
    assert has_element?(view, "#drafts-status", "Draft restored. No drafts stashed.")
  end

  test "a draft is not handed to a box that has text in it", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Stashed earlier")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()

    # The browser says the box is not empty. Nothing is swapped: the draft
    # stays where it is, nothing new is stashed and the list closes.
    take(view, draft.id, false)
    assert_reply view, %{body: nil}

    assert [%{id: id, body: "Stashed earlier"}] = Drafts.list()
    assert id == draft.id
    refute has_element?(view, "#drafts-list")
    assert has_element?(view, "#drafts-count", "1")

    # A page that does not say what its box holds is treated the same, as
    # is one that still sends the text the way the swap did.
    render_hook(view, "take_draft", %{id: draft.id})
    assert_reply view, %{body: nil}
    render_hook(view, "take_draft", %{id: draft.id, current: "Being typed"})
    assert_reply view, %{body: nil}

    assert [%{id: ^id, body: "Stashed earlier"}] = Drafts.list()
  end

  test "text in the box closes the list", %{conn: conn} do
    {:ok, _draft} = Drafts.stash("Stashed earlier")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#drafts-open") |> render_click()
    assert has_element?(view, "#drafts-list")

    # The Composer hook sends this when the box gets text while the list
    # is open. The focus stays in the box.
    render_hook(view, "close_drafts", %{})

    refute has_element?(view, "#drafts-list")
    assert has_element?(view, "#drafts-open[aria-expanded=false]")
    refute_push_event view, "composer:focus", %{}, 50
  end

  test "a draft taken elsewhere leaves the box alone", %{conn: conn} do
    {:ok, draft} = Drafts.stash("Taken on the phone")
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, _body} = Drafts.take(draft.id)

    take(view, draft.id)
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
    assert has_element?(again, "#draft-stash-count", "2")

    # So does one taken there, on both buttons.
    [%{id: id} | _] = Drafts.list()
    take(phone_view, id)
    assert_reply phone_view, %{body: "From the phone"}
    assert has_element?(again, "#drafts-count", "1")
    assert has_element?(again, "#draft-stash-count", "1")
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
