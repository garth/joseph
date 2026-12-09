defmodule JosephWeb.DashboardLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks

  defp coordinator do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  test "offers to start the coordinator when there is none", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#coordinator-missing")
    refute has_element?(view, "#message-form")

    view |> element("#start-coordinator") |> render_click()

    assert has_element?(view, "#message-form")
    assert %{kind: "coordinator"} = Sessions.coordinator()
  end

  test "a message goes to the coordinator and its reply appears", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#messages-empty")

    view |> form("#message-form", message: %{body: "Fix ticket X"}) |> render_submit()

    assert [%{body: "Fix ticket X", sender: "user"}] =
             Sessions.list_inputs(session.id)

    assert render(view) =~ "Fix ticket X"

    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "On it.")
    assert render(view) =~ "On it."

    # What the coordinator says is Markdown; what the user typed is not.
    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "The task **finished**.")
    assert has_element?(view, "#messages .markdown strong", "finished")
    refute has_element?(view, "#messages .markdown", "Fix ticket X")
  end

  test "an empty message is not sent", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#message-form", message: %{body: "   "}) |> render_submit()
    assert Sessions.list_inputs(session.id) == []
  end

  test "tasks appear, change and go as they do on the server", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#tasks-empty")

    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    assert has_element?(view, "#task-#{task.id}", "fix-login")
    assert has_element?(view, "#task-#{task.id}", "running")
    assert has_element?(view, "#task-count", "1")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    assert has_element?(view, "#task-#{task.id}", "completed")

    {:ok, _} = Tasks.archive_task(session, task.id)
    refute has_element?(view, "#task-#{task.id}")
    assert has_element?(view, "#task-count", "0")

    # Archived tasks can be shown, so their pages and files stay in reach.
    view |> element("#toggle-archived") |> render_click()
    assert has_element?(view, "#task-#{task.id}", "archived")

    view |> element("#toggle-archived") |> render_click()
    refute has_element?(view, "#task-#{task.id}")
  end

  test "each task and the coordinator show their harness, model and effort", %{conn: conn} do
    session = coordinator()
    {:ok, plain} = Tasks.start_task(session, %{brief: "a", name: "plain"})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#coordinator-settings",
             "claude-code · default model · default effort"
           )

    assert has_element?(
             view,
             "#task-#{plain.id}-settings",
             "claude-code · default model · default effort"
           )

    {:ok, chosen} = Tasks.start_task(session, %{brief: "a", model: "opus", effort: "high"})

    assert has_element?(
             view,
             "#task-#{chosen.id}-settings",
             "claude-code · model opus · effort high"
           )

    :ok = Sessions.signal(plain.id, "turn_ended", %{"model" => "claude-fable-5-2"})

    assert has_element?(
             view,
             "#task-#{plain.id}-settings",
             "model claude-fable-5-2 (default) · default effort"
           )

    :ok = Sessions.signal(session.id, "turn_ended", %{"effort" => "medium"})
    assert has_element?(view, "#coordinator-settings", "effort medium (default)")
  end

  test "a task with a pull request shows it as a link beside the task", %{conn: conn} do
    session = coordinator()
    {:ok, plain} = Tasks.start_task(session, %{brief: "a", name: "plain"})
    {:ok, task} = Tasks.start_task(session, %{brief: "b", name: "with-pr"})
    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "#task-#{task.id}-pr")

    url = "https://github.com/example/app/pull/7"
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", pr_url: url})

    assert has_element?(
             view,
             ~s(#task-#{task.id}-pr[href="#{url}"][target="_blank"]),
             "Pull request #7"
           )

    # The link to the session does not hold the link to the pull request.
    assert has_element?(view, ~s(#task-#{task.id}-link[href="/sessions/#{task.id}"]))
    refute has_element?(view, "#task-#{task.id}-link #task-#{task.id}-pr")
    refute has_element?(view, "#task-#{plain.id}-pr")

    # A page opened later shows it too.
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#task-#{task.id}-pr", "Pull request #7")
  end

  test "a new conversation replaces the coordinator", %{conn: conn} do
    session = coordinator()
    {:ok, _} = Coordinator.send_message("the word is marmalade")
    {:ok, view, _html} = live(conn, ~p"/")
    assert render(view) =~ "the word is marmalade"

    view |> element("#new-conversation") |> render_click()

    assert Sessions.coordinator().id != session.id
    assert Sessions.get_session(session.id).status == "cancelled"
    refute render(view) =~ "the word is marmalade"
    assert has_element?(view, "#messages-empty")
  end

  test "a permission request can be allowed from the dashboard", %{conn: conn} do
    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "builder"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#permissions")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          tool_name: "Bash",
          tool_input: %{command: "make install"}
        })
      end)

    [request] = wait_for(fn -> Sessions.open_permissions() end)
    key = "#{task.id}-#{request.seq}"

    assert has_element?(view, "#permission-#{key}", "make install")
    assert has_element?(view, "#permission-#{key}", "builder")

    view |> element("#allow-#{key}") |> render_click()

    assert {:ok, %{behavior: "allow"}} = Task.await(asking)
    refute has_element?(view, "#permissions")

    answered = task.id |> Sessions.list_events() |> Enum.find(&(&1.type == "permission_answered"))
    assert %{sender: "user", device: device} = answered
    assert is_binary(device)
  end

  defp wait_for(fun, attempts \\ 50) do
    case fun.() do
      [] when attempts > 0 ->
        Process.sleep(20)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end
end
