defmodule JosephWeb.SessionLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the login", name: "fix-login"})
    %{coordinator: coordinator, task: task}
  end

  test "shows the session, its workspace and its log", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "h1", "fix-login")
    assert has_element?(view, "#workspace", "scratch")
    assert has_element?(view, "#event-1", "Session created")
    assert has_element?(view, "#events", "Fix the login")
    assert has_element?(view, "#terminal-#{task.id}[phx-hook=Terminal][data-token]")
  end

  test "shows the harness, model and effort, and what the harness reports",
       %{conn: conn, coordinator: coordinator, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert has_element?(view, "#session-settings", "claude-code · default model · default effort")

    :ok =
      Sessions.signal(task.id, "turn_ended", %{"model" => "claude-opus-5-5", "effort" => "high"})

    assert has_element?(
             view,
             "#session-settings",
             "claude-code · model claude-opus-5-5 (default) · effort high (default)"
           )

    assert has_element?(view, "#events", "model claude-opus-5-5 · effort high")

    {:ok, chosen} = Tasks.start_task(coordinator, %{brief: "a", model: "haiku", effort: "low"})
    :ok = Sessions.signal(chosen.id, "turn_ended", %{"model" => "claude-haiku-5-5"})

    {:ok, view, _html} = live(conn, ~p"/sessions/#{chosen.id}")

    assert has_element?(
             view,
             "#session-settings",
             "claude-code · model haiku (claude-haiku-5-5 in use) · effort low"
           )
  end

  test "the log grows as things happen", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    {:ok, _} = Tasks.report_progress(task, "Half way there")
    assert has_element?(view, "#events", "Half way there")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "All fixed", changes: ["login.ex"]})
    assert has_element?(view, "#events", "All fixed")
    assert has_element?(view, "#events", "Changed: login.ex")
    assert has_element?(view, "#terminal-none")
    refute has_element?(view, "#input-form")
  end

  test "a message is queued for the session", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    view |> form("#input-form", message: %{body: "Use the main branch"}) |> render_submit()

    assert [_, %{body: "Use the main branch", sender: "user", state: "queued"}] =
             Sessions.list_inputs(task.id)

    assert has_element?(view, "#events", "Message from you")
  end

  test "cancel, then archive", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#archive-session")

    view |> element("#cancel-session") |> render_click()
    assert Sessions.get_session(task.id).status == "cancelled"
    refute has_element?(view, "#cancel-session")

    view |> element("#archive-session") |> render_click()
    assert Sessions.get_session(task.id).status == "archived"
    assert has_element?(view, "#workspace", "removed")
  end

  test "a permission request can be refused", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          tool_name: "Bash",
          tool_input: %{command: "rm -rf build"}
        })
      end)

    # The page hears of the request as an event.
    Process.sleep(100)
    [request] = Sessions.open_permissions(task.id)
    key = "#{task.id}-#{request.seq}"
    assert has_element?(view, "#permission-#{key}", "rm -rf build")

    view |> element("#deny-#{key}") |> render_click()

    assert {:ok, %{behavior: "deny", message: message}} = Task.await(asking)
    assert message =~ "refused"
    refute has_element?(view, "#permissions")
  end

  test "a task's pull request is a link, once it has one", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#pull-request")

    url = "https://github.com/example/app/pull/12"
    {:ok, _} = Tasks.complete_task(task, %{outcome: "All fixed", pr_url: url})

    assert has_element?(
             view,
             ~s(#pull-request[href="#{url}"][target="_blank"]),
             "Pull request #12"
           )

    assert has_element?(view, "#events", "Pull request: #{url}")
  end

  test "the coordinator has a page too", %{conn: conn, coordinator: coordinator} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{coordinator.id}")
    assert has_element?(view, "h1", "Joseph")
    refute has_element?(view, "header", "coordinator")
  end

  test "an unknown session goes back to the dashboard", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/"}}} =
             live(conn, ~p"/sessions/#{Ecto.UUID.generate()}")

    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/sessions/nonsense")
  end
end
