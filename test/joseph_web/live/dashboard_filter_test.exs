defmodule JosephWeb.DashboardFilterTest do
  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers, only: [create_session: 1]

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: Sessions.get_session(coordinator.id)}
  end

  defp say(coordinator, text, about \\ nil) do
    {:ok, _} = Tasks.notify_user(Sessions.get_session(coordinator.id), text, about)
  end

  defp shown?(view, text), do: has_element?(view, "#messages > div", text)

  test "a card has a control that filters and a link to the session page", %{conn: conn} do
    task = create_session(%{name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/")

    # The card's main area filters, in this page, with no state yet.
    assert has_element?(
             view,
             ~s|a#task-#{task.id}-link[data-phx-link="patch"][href="/?task=#{task.id}"]:not([aria-current])|
           )

    assert has_element?(view, "#task-#{task.id}-link .sr-only", "Show Joseph's messages about")

    # The session page is a link of its own, a plain one, so a modified
    # click opens a new tab, and it is not inside the main area.
    assert has_element?(
             view,
             ~s|a#task-#{task.id}-session[data-phx-link="redirect"][href="/sessions/#{task.id}"]| <>
               ~s|[aria-label="Open session"]|
           )

    refute has_element?(view, "#task-#{task.id}-link #task-#{task.id}-session")
    # A column 44 pixels wide (w-11), as tall as the card.
    assert has_element?(view, "#task-#{task.id}-session.w-11")
  end

  test "clicking a card filters the conversation, and clicking it again clears it",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    other = create_session(%{name: "tidy-site"})

    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("#message-form", message: %{body: "Fix the login"}) |> render_submit()
    say(coordinator, "Login fixed.", [task.id])
    say(coordinator, "Site tidied.", [other.id])
    say(coordinator, "Both are done.", [task.id, other.id])
    say(coordinator, "Hello.", [])

    refute has_element?(view, "#conversation-filter")

    view |> element("#task-#{task.id}-link") |> render_click()
    assert_patch(view, ~p"/?task=#{task.id}")

    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
    assert has_element?(view, "#conversation-filter-name", "fix-login")

    assert has_element?(
             view,
             ~s|#conversation-filter-session[href="/sessions/#{task.id}"][aria-label="Open session"]|
           )

    assert has_element?(view, "#messages[data-filter='#{task.id}']")
    assert has_element?(view, "#conversation-filter-status", "Showing 2 messages about fix-login")

    assert shown?(view, "Login fixed.")
    assert shown?(view, "Both are done.")
    refute shown?(view, "Site tidied.")
    refute shown?(view, "Hello.")
    # The user's own messages carry no task, so they are left out.
    refute shown?(view, "Fix the login")

    # The card says it is the filter, and a second click clears it.
    assert has_element?(view, ~s|#task-#{task.id}-link[aria-current="true"][href="/"]|)
    assert has_element?(view, "#task-#{task.id}-link .hero-funnel-mini")
    refute has_element?(view, "#task-#{other.id}-link[aria-current]")

    view |> element("#task-#{task.id}-link") |> render_click()
    assert_patch(view, ~p"/")

    refute has_element?(view, "#conversation-filter")
    refute has_element?(view, "#messages[data-filter]")
    refute has_element?(view, "#task-#{task.id}-link[aria-current]")

    for text <- ["Fix the login", "Login fixed.", "Site tidied.", "Both are done.", "Hello."],
        do: assert(shown?(view, text))

    assert has_element?(view, "#conversation-filter-status", "Showing the whole conversation.")
  end

  test "the bar's clear control shows the whole conversation again",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    say(coordinator, "Login fixed.", [task.id])
    say(coordinator, "Hello.", [])

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    refute shown?(view, "Hello.")

    view |> element("#conversation-filter-clear") |> render_click()
    assert_patch(view, ~p"/")
    assert shown?(view, "Hello.")
    assert shown?(view, "Login fixed.")
  end

  test "the filter is in the address, and comes back with it",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    say(coordinator, "Login fixed.", [task.id])
    say(coordinator, "Hello.", [])

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    assert has_element?(view, "#conversation-filter-name", "fix-login")
    assert shown?(view, "Login fixed.")
    refute shown?(view, "Hello.")

    # Back and forward are patches to the addresses visited.
    render_patch(view, ~p"/")
    assert shown?(view, "Hello.")
    render_patch(view, ~p"/?task=#{task.id}")
    refute shown?(view, "Hello.")
  end

  test "an unknown or archived task in the address clears the filter", %{conn: conn} do
    # On the first load that is a redirect to the address without it.
    for id <- ["nonsense", Ecto.UUID.generate()] do
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/?task=#{id}")
    end

    archived = create_session(%{name: "old"})
    Repo.update_all(Session |> where(id: ^archived.id), set: [status: "archived"])

    assert {:error, {:live_redirect, %{to: "/?expanded=archived"}}} =
             live(conn, ~p"/?page=1&expanded=archived&task=#{archived.id}")

    # On a page already open, a patch puts the address right.
    {:ok, view, _html} = live(conn, ~p"/")
    render_patch(view, ~p"/?task=#{Ecto.UUID.generate()}")
    assert_patch(view, ~p"/")
    refute has_element?(view, "#conversation-filter")
  end

  test "Joseph's own session is not a task to filter by",
       %{conn: conn, coordinator: coordinator} do
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/?task=#{coordinator.id}")
  end

  test "an empty result says so, unlike an empty conversation",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    say(coordinator, "Hello.", [])

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    assert has_element?(view, "#messages-empty-filtered", "No messages about this task yet")
    assert has_element?(view, ~s|#messages-empty-clear[href="/"]|)
    refute has_element?(view, "#messages-empty", "Tell Joseph what you want done")

    assert has_element?(
             view,
             "#conversation-filter-status",
             "Showing no messages about fix-login"
           )
  end

  test "while filtered, messages about the task arrive and others are counted",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    other = create_session(%{name: "tidy-site"})

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    refute has_element?(view, "#conversation-filter-hidden")

    say(coordinator, "Login fixed.", [task.id])
    assert shown?(view, "Login fixed.")
    refute has_element?(view, "#conversation-filter-hidden")

    say(coordinator, "Site tidied.", [other.id])
    refute shown?(view, "Site tidied.")
    assert has_element?(view, "#conversation-filter-hidden", "1")

    assert has_element?(
             view,
             ~s|#conversation-filter-clear[aria-label="Show the whole conversation, 1 new message about other things"]|
           )

    # The message box still sends to Joseph, the filter stays, and the
    # user's message is counted with the others.
    view |> form("#message-form", message: %{body: "Thanks"}) |> render_submit()
    assert [%{body: "Thanks"}] = Sessions.list_inputs(coordinator.id)
    assert has_element?(view, "#conversation-filter[data-task='#{task.id}']")
    refute shown?(view, "Thanks")
    assert has_element?(view, "#conversation-filter-hidden", "2")

    # Clearing shows them all and the count goes.
    render_patch(view, ~p"/")
    assert shown?(view, "Site tidied.")
    assert shown?(view, "Thanks")

    render_patch(view, ~p"/?task=#{task.id}")
    refute has_element?(view, "#conversation-filter-hidden")
  end

  test "a message guessed to be about the task is matched",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login", parent_id: coordinator.id})
    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    {:ok, _} = Sessions.set_status(task.id, "starting")
    {:ok, _} = Sessions.set_status(task.id, "running")
    {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "done"})
    say(coordinator, "The login task is finished.")

    assert shown?(view, "The login task is finished.")
  end

  test "a message stored before messages named their tasks matches no task",
       %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})

    {:ok, _} =
      Sessions.append_event(coordinator.id, %{
        type: "user_notified",
        sender: "session/#{coordinator.id}",
        payload: %{message: "From before.", projects: []}
      })

    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
    refute shown?(view, "From before.")
    assert has_element?(view, "#messages-empty-filtered")

    {:ok, view, _html} = live(conn, ~p"/")
    assert shown?(view, "From before.")
  end

  test "a task archived while it is the filter stops being it", %{conn: conn} do
    task = create_session(%{name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    {:ok, _} = Sessions.set_status(task.id, "starting")
    {:ok, _} = Sessions.set_status(task.id, "running")
    {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "done"})
    {:ok, _} = Sessions.archive(task.id)

    assert_patch(view, ~p"/")
    refute has_element?(view, "#conversation-filter")
  end

  test "a task on another page can be the filter, and paging keeps it", %{conn: conn} do
    oldest = create_session(%{name: "the oldest"})
    for n <- 1..20, do: create_session(%{name: "task #{n}"})

    {:ok, view, _html} = live(conn, ~p"/?task=#{oldest.id}")
    refute has_element?(view, "#task-#{oldest.id}")
    assert has_element?(view, "#conversation-filter-name", "the oldest")

    assert has_element?(view, ~s|#tasks-next[href="/?page=2&task=#{oldest.id}"]|)
    view |> element("#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2&task=#{oldest.id}")

    # On its own page the card shows it is the filter, and clearing from
    # it keeps the page.
    assert has_element?(view, ~s|#task-#{oldest.id}-link[aria-current="true"][href="/?page=2"]|)
    view |> element("#task-#{oldest.id}-link") |> render_click()
    assert_patch(view, ~p"/?page=2")
  end

  test "a task that waits on another page is not hoisted, and the pager says so",
       %{conn: conn, coordinator: coordinator} do
    waiting = create_session(%{name: "needs you"})

    for n <- 1..20 do
      busy = create_session(%{name: "task #{n}"})
      {:ok, _} = Sessions.set_status(busy.id, "starting")
      {:ok, _} = Sessions.set_status(busy.id, "running")
    end

    Repo.update_all(Session |> where(id: ^waiting.id), set: [attention: "stalled"])
    say(coordinator, "It needs you.", [waiting.id])

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#task-#{waiting.id}")
    assert has_element?(view, ~s|#tasks-next[data-tone="paused"]|)

    view |> element("#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")

    view |> element("#task-#{waiting.id}-link") |> render_click()
    assert_patch(view, ~p"/?page=2&task=#{waiting.id}")
    assert has_element?(view, ~s|#task-#{waiting.id}-link[aria-current="true"]|)
    assert shown?(view, "It needs you.")
  end

  test "a click on a card tells the browser, which closes the tasks panel", %{conn: conn} do
    task = create_session(%{name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/")

    assert view |> element("#task-#{task.id}-link") |> render() =~ "joseph:task-filtered"
  end
end
