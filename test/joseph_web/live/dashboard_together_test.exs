defmodule JosephWeb.DashboardTogetherTest do
  # The dashboard's address holds four things at once: the page of tasks,
  # whether archived ones are shown, the search and the task the
  # conversation is filtered by. Each was built apart from the others, so
  # these tests check that a control which changes one keeps the rest, and
  # that reactions and the parts of a task's card hold up under a filter.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: coordinator}
  end

  defp joseph(coordinator), do: Sessions.get_session(coordinator.id)

  defp say(coordinator, text, about, reactions \\ nil) do
    {:ok, event} = Tasks.notify_user(joseph(coordinator), text, about, reactions)
    event.seq
  end

  defp search(view, text) do
    view |> form("#tasks-search", search: %{text: text}) |> render_change()
  end

  defp shown?(view, text), do: has_element?(view, "#messages > div", text)

  defp href(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> hd()
  end

  # The query of an address, as a map, so the order of its parts does not
  # matter.
  defp query(path),
    do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  test "a card's filter link keeps the search and the archived tasks", %{conn: conn} do
    task = create_session(%{name: "weekly report"})
    {:ok, view, _html} = live(conn, ~p"/?expanded=archived&search=report")

    assert query(href(view, "#task-#{task.id}-link")) ==
             %{"expanded" => "archived", "search" => "report", "task" => task.id}

    view |> element("#task-#{task.id}-link") |> render_click()

    # The filter is on, the search is as it was, and the card now leads
    # back to the same list with no filter.
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
    assert has_element?(view, "#tasks-header[data-open]")
    assert has_element?(view, "#tasks-search-status", "1 task matches “report”.")

    assert query(href(view, "#task-#{task.id}-link")) ==
             %{"expanded" => "archived", "search" => "report"}

    assert query(href(view, "#conversation-filter-clear")) ==
             %{"expanded" => "archived", "search" => "report"}
  end

  test "searching and closing the search keep the task filter", %{conn: conn} do
    task = create_session(%{name: "weekly report"})
    _other = create_session(%{name: "tidy the garden"})
    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    search(view, "report")
    assert_patch(view, ~p"/?search=report&task=#{task.id}")
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
    assert has_element?(view, ~s|#task-#{task.id}-link[aria-current="true"]|)

    # A search that does not find the filtered task leaves the filter on.
    search(view, "garden")
    assert_patch(view, ~p"/?search=garden&task=#{task.id}")
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
    refute has_element?(view, "#task-#{task.id}")

    render_hook(view, "close_search", %{})
    assert_patch(view, ~p"/?task=#{task.id}")
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
  end

  test "the pager and a group toggle keep the search and the filter", %{conn: conn} do
    tasks = for n <- 1..21, do: create_session(%{name: "report #{n}"})
    task = List.last(tasks)
    {:ok, view, _html} = live(conn, ~p"/?search=report&task=#{task.id}")

    assert query(href(view, "#tasks-next")) ==
             %{"page" => "2", "search" => "report", "task" => task.id}

    view |> element("#tasks-group-queued-toggle") |> render_click()
    assert_patch(view, ~p"/?collapsed=queued&search=report&task=#{task.id}")
    {:ok, view, _html} = live(conn, ~p"/?search=report&task=#{task.id}")

    view |> element("#tasks-next") |> render_click()
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")

    assert query(href(view, "#tasks-previous")) == %{"search" => "report", "task" => task.id}
  end

  test "a filter that is dropped from the address leaves the search in it", %{conn: conn} do
    create_session(%{name: "weekly report"})
    missing = Ecto.UUID.generate()

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/?search=report&task=#{missing}")
    assert query(to) == %{"search" => "report"}
  end

  test "a message with reactions is stored with its tasks and shows under the filter",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    other = create_session(%{name: "tidy-site"})

    question = say(coordinator, "Merge the login fix?", [task.id], ["👍", "👎"])
    elsewhere = say(coordinator, "Tidy the site as well?", [other.id], ["👍", "👎"])

    event = Sessions.get_event(coordinator.id, question)
    assert event.payload["tasks"] == [task.id]
    assert [%{"emoji" => "👍"}, %{"emoji" => "👎"}] = event.payload["reactions"]

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    assert shown?(view, "Merge the login fix?")
    refute shown?(view, "Tidy the site as well?")

    # The options can be used while filtered.
    view |> element("#messages-#{question}-reactions-0") |> render_click()
    assert has_element?(view, "button#messages-#{question}-reactions-0[data-state=chosen]")

    # An answer to a message the filter hides does not bring that message
    # in, and neither does Joseph's reaction to one of the user's own.
    {:ok, _} = Reactions.choose(joseph(coordinator), elsewhere, "👍", %{})
    refute shown?(view, "Tidy the site as well?")
    refute has_element?(view, "#messages-#{elsewhere}")

    # Cleared, both are there with the choices made.
    view |> element("#conversation-filter-clear") |> render_click()
    assert has_element?(view, "button#messages-#{question}-reactions-0[data-state=chosen]")
    assert has_element?(view, "button#messages-#{elsewhere}-reactions-0[data-state=chosen]")
  end

  test "Joseph's reaction to a hidden message of the user's stays hidden",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    say(coordinator, "Login fixed.", [task.id])

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    view |> form("#message-form", message: %{body: "Thanks"}) |> render_submit()
    refute shown?(view, "Thanks")

    {:ok, _} = Reactions.react_to_user(joseph(coordinator), "👍")
    refute shown?(view, "Thanks")
    assert shown?(view, "Login fixed.")

    view |> element("#conversation-filter-clear") |> render_click()
    assert shown?(view, "Thanks")
    assert has_element?(view, "[id$=-reaction] .emoji", "👍")
  end

  test "a reaction to a message with files quotes what the user wrote, and both show",
       %{conn: conn, coordinator: coordinator} do
    Joseph.AttachmentFixtures.clear_uploads_on_exit()

    picture =
      Joseph.AttachmentFixtures.attach(
        coordinator.id,
        "Login page.png",
        Joseph.AttachmentFixtures.png()
      )

    notes = Joseph.AttachmentFixtures.attach(coordinator.id, "notes.txt", "to do")

    send = fn body, files ->
      {:ok, _} =
        Sessions.send_input(coordinator.id, %{body: body, sender: "user", attachments: files})
    end

    # What Joseph is given has the list of files after the text. The quote
    # is the text alone.
    send.("Why is this button grey?", [picture])
    {:ok, event} = Reactions.react_to_user(joseph(coordinator), "👀")
    assert event.payload["quote"] == "Why is this button grey?"

    # A message that is files alone is told by their names. The turn ends
    # first, so that Joseph is given it.
    :ok = Sessions.signal(coordinator.id, "turn_ended", nil)
    send.("", [picture, notes])
    {:ok, event} = Reactions.react_to_user(joseph(coordinator), "👍")
    assert event.payload["quote"] == "Login page.png, notes.txt"

    {:ok, view, _html} = live(conn, ~p"/")
    assert shown?(view, "Why is this button grey?")
    refute render(view) =~ "joseph-attachments"
    assert has_element?(view, "#messages [id$=-attachments]")
    assert has_element?(view, "[id$=-reaction] .emoji", "👀")
    assert has_element?(view, "[id$=-reaction] .emoji", "👍")
  end

  test "a card has its times, settings and progress note beside the two links", %{conn: conn} do
    task = running_session(%{name: "fix-login", harness: "claude-code"})
    {:ok, _} = Tasks.report_progress(task, "Half of the tests pass.")

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    card = "#task-#{task.id}"

    # No part of the card moves on hover, and the card marks the filter.
    refute view |> element(card) |> render() =~ "translate"
    assert has_element?(view, ~s|#{card} #{card}-link[aria-current="true"]|)
    # The session link is in the card's right-hand column, outside the card's own link.
    assert has_element?(view, "#{card} > div > #{card}-session[aria-label='Open session']")
    refute has_element?(view, "#{card}-link #{card}-session")
    assert has_element?(view, "#{card}-link #{card}-times #{card}-elapsed")
    assert has_element?(view, "#{card}-link #{card}-settings", "claude-code")
    assert has_element?(view, "#{card}-link #{card}-note", "Half of the tests pass.")

    # A note that arrives redraws the card, which is still the filter.
    {:ok, _} = Tasks.report_progress(Sessions.get_session(task.id), "All of the tests pass.")
    assert has_element?(view, "#{card}-link #{card}-note", "All of the tests pass.")
    assert has_element?(view, ~s|#{card}-link[aria-current="true"]|)
  end
end
