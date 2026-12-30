defmodule JosephWeb.SessionLiveTest do
  use JosephWeb.ConnCase

  import Ecto.Query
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

  test "the terminal has a row of touch keys, each with a name, and Ctrl's own keys are hidden",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    row = "#terminal-#{task.id} #terminal-keys[role=group][aria-label]"

    for name <- ~w(esc tab left up down right enter) do
      assert has_element?(view, "#{row} [data-terminal-key=#{name}][aria-label]:not([hidden])")
    end

    for name <- ~w(shift-tab ctrl-c ctrl-d ctrl-o ctrl-t ctrl-x) do
      assert has_element?(view, "#{row} [data-terminal-key=#{name}][aria-label][hidden]")
    end

    for name <- ~w(left up down right) do
      assert has_element?(view, "#terminal-key-#{name}[data-terminal-repeat]")
    end

    refute has_element?(view, "#terminal-key-enter[data-terminal-repeat]")
    assert has_element?(view, "#terminal-key-ctrl[data-terminal-ctrl][aria-pressed=false]")
  end

  test "the terminal shows no control button until another window attaches, and the message box says what it is for",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    # The Terminal hook unhides the button when a second window attaches.
    assert has_element?(view, "#terminal-#{task.id} [data-terminal-control][hidden]")

    # Copy and Paste are icons, named for a screen reader. The copy button
    # has a hidden dot that the hook shows while a copy waits.
    assert has_element?(
             view,
             "#terminal-copy[data-terminal-copy][aria-label=Copy][title] .hero-document-duplicate"
           )

    assert has_element?(view, "#terminal-copy [data-terminal-copy-ready][hidden]")
    refute has_element?(view, "#terminal-copy", "Copy")

    assert has_element?(
             view,
             "#terminal-paste[data-terminal-paste][aria-label=Paste][title] .hero-clipboard"
           )

    refute has_element?(view, "#terminal-paste", "Paste")

    assert has_element?(
             view,
             "#input-body[aria-describedby=input-help][placeholder*='delivered when it is ready']"
           )

    assert has_element?(view, "#input-help", "dropped only if you say so")
    assert has_element?(view, "#input-help", "not recorded")

    view |> element("#cancel-session") |> render_click()
    refute has_element?(view, "#input-form")
    refute has_element?(view, "#input-help")
  end

  test "the message box is the dashboard's: the paperclip inside the box and a send button that is an icon",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    # The paperclip is inside the box's outline, after the text, and the
    # session page has no stash button beside it.
    assert has_element?(
             view,
             "#input-form > #input-box.glass-field > #input-composer[phx-update=ignore] + button#attach-files:last-child"
           )

    assert has_element?(
             view,
             "#input-composer > textarea#input-body[phx-hook=Composer][rows='1'][name='message[body]'][aria-label]"
           )

    refute has_element?(view, "#input-form [data-stash]")

    # The send button is an icon alone, with its name for a screen reader.
    assert has_element?(view, "#input-form > button#input-send[type=submit][aria-label=Send]")
    refute has_element?(view, "#input-send", "Send")
    assert has_element?(view, "#input-send .hero-paper-airplane")
  end

  test "the box keeps its unsent text in the browser, under the task's own name",
       %{conn: conn, task: task} do
    # A reload after an update (JosephWeb.StalePage) would otherwise lose it.
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "textarea#input-body[data-keep='joseph:input:#{task.id}']")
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

  test "a task that stopped without a report says so, with what it wrote last",
       %{conn: conn, coordinator: coordinator, task: task} do
    Application.put_env(:joseph, :unreported_stop_grace, 0)
    on_exit(fn -> Application.put_env(:joseph, :unreported_stop_grace, nil) end)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#attention")

    :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "Which branch?"})
    refute has_element?(view, "#attention")
    assert has_element?(view, "#events", "The task was reminded to use its tools.")

    :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "main or dev?"})
    assert has_element?(view, "#attention", "Stopped without a report")
    assert has_element?(view, "#attention-message", "main or dev?")
    assert has_element?(view, "header [data-attention=stopped_without_report]")
    assert has_element?(view, "#events", "Reported upstream.")

    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "main")
    refute has_element?(view, "#attention")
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

  test "the latest progress note is at the top of the page while the task is open",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#progress-note")

    {:ok, _} = Tasks.report_progress(task, "Half way there")
    assert has_element?(view, "#progress-note", "Half way there")
    refute has_element?(view, "#progress-note[data-important]")

    {:ok, _} = Tasks.report_progress(task, "Building the importer too", nil, important: true)
    assert has_element?(view, "#progress-note[data-important]", "Building the importer too")
    refute has_element?(view, "#progress-note", "Half way there")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "All fixed"})
    refute has_element?(view, "#progress-note")
  end

  test "an important note is marked in the log, and a long turn with no note is shown",
       %{conn: conn, task: task} do
    Application.put_env(:joseph, :progress_reminder_after, 40)
    on_exit(fn -> Application.put_env(:joseph, :progress_reminder_after, nil) end)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    {:ok, routine} = Tasks.report_progress(task, "Tests written")
    {:ok, important} = Tasks.report_progress(task, "Scope grew", nil, important: true)

    assert has_element?(view, "#event-#{routine.seq}", "Progress note")
    refute has_element?(view, "#event-#{routine.seq} .hero-flag-mini")
    assert has_element?(view, "#event-#{important.seq}", "Important progress note")
    assert has_element?(view, "#event-#{important.seq} .hero-flag-mini")

    Process.sleep(60)
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert has_element?(view, "#no-note[phx-hook=NoteAge]", "No progress note for 0 min")
    refute has_element?(view, "#no-note[hidden]")
  end

  test "the log has a button back to its end", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "#events[phx-hook=ScrollBottom][data-jump=events-jump]")
    assert has_element?(view, "#events-jump[phx-update=ignore]")
    assert has_element?(view, "button#events-jump-button[inert][aria-label][data-label]")
    assert has_element?(view, "#events-jump-button [data-count][hidden]")

    {:ok, _} = Tasks.report_progress(task, "Half way there")
    assert has_element?(view, "#events", "Half way there")
    assert has_element?(view, "#events-jump-button")
  end

  test "a message is queued for the session", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    view |> form("#input-form", message: %{body: "Use the main branch"}) |> render_submit()

    assert [_, %{body: "Use the main branch", sender: "user", state: "queued"}] =
             Sessions.list_inputs(task.id)

    assert has_element?(view, "#events", "Message from you")
  end

  test "a message to a task that waits answers the question the page shows, once",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#input-question")

    {:ok, _} = Tasks.request_input(task, "Which branch?")
    assert has_element?(view, "#input-question", "Answering: Which branch?")
    [%{seq: old}] = Sessions.list_events(task.id) |> Enum.filter(&(&1.type == "input_requested"))

    {:ok, _} = Tasks.request_input(task, "Which folder?")
    assert has_element?(view, "#input-question", "Answering: Which folder?")
    before = length(Sessions.list_inputs(task.id))

    # A page that still shows the first question answers nothing.
    form = form(view, "#input-form", message: %{body: "main"})
    render_submit(form, %{message: %{question: "#{old}"}})
    assert has_element?(view, "#flash-error", "Your text is still in the box.")
    assert_push_event(view, "composer:refused", %{})
    assert length(Sessions.list_inputs(task.id)) == before

    view |> form("#input-form", message: %{body: "lib"}) |> render_submit()
    assert %{sender: "user", body: body} = List.last(Sessions.list_inputs(task.id))
    assert body =~ "Which folder?"
    assert body =~ "lib"
  end

  test "the workspace has a link to the editor while the server has one and the folder is there",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#workspace-code")

    Joseph.EditorUpstream.configure("/run/joseph-editor/editor.sock")
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(
             view,
             ~s(a#workspace-code[href="/code/#{task.workspace_id}"][target="_blank"]),
             "Open in VS Code"
           )

    assert has_element?(view, "a#workspace-code .hero-pencil-square-mini")
    refute has_element?(view, "a#workspace-code .hero-code-bracket-mini")

    view |> element("#cancel-session") |> render_click()
    view |> element("#archive-session") |> render_click()
    assert has_element?(view, "#workspace", "removed")
    refute has_element?(view, "#workspace-code")
  end

  describe "the editor link for each kind of workspace" do
    setup %{task: task} do
      Joseph.EditorUpstream.configure("/run/joseph-editor/editor.sock")
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)
      %{task: task}
    end

    # Points the task at a workspace row, as a task made in that kind of
    # workspace would be.
    defp use_workspace(task, attrs) do
      workspace = Joseph.Repo.insert!(struct!(Joseph.Workspaces.Workspace, attrs))

      Joseph.Repo.update_all(
        from(s in Joseph.Sessions.Session, where: s.id == ^task.id),
        set: [workspace_id: workspace.id]
      )

      workspace
    end

    defp folder(name) do
      path =
        Path.join(Joseph.Paths.get(:workspaces), "#{name}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(path)
      on_exit(fn -> File.rm_rf!(path) end)
      path
    end

    test "a worktree, a scratch area and a named workspace each link to their own folder",
         %{conn: conn, task: task} do
      for {type, attrs} <- [
            {"repo", %{repo: "app", branch: "fix"}},
            {"scratch", %{}},
            {"named", %{}}
          ] do
        workspace = use_workspace(task, Map.merge(%{type: type, path: folder(type)}, attrs))
        {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

        assert has_element?(
                 view,
                 ~s(a#workspace-code[href="/code/#{workspace.id}"][target="_blank"][rel="noopener"]),
                 "Open in VS Code"
               )
      end
    end

    test "a direct-lane checkout links to the listed repository's folder",
         %{conn: conn, task: task} do
      path = folder("checkout")
      Application.put_env(:joseph, :repos, %{"app" => path})

      workspace =
        use_workspace(task, %{
          type: "repo",
          repo: "app",
          branch: "main",
          lane: "direct",
          path: path
        })

      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(view, ~s(a#workspace-code[href="/code/#{workspace.id}"]))
    end

    test "there is no link for a task with no folder", %{conn: conn, task: task} do
      use_workspace(task, %{type: "none"})
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(view, "#workspace")
      refute has_element?(view, "#workspace-code")
    end

    test "there is no link once the folder is removed or gone", %{conn: conn, task: task} do
      path = folder("wt")

      workspace =
        use_workspace(task, %{type: "repo", repo: "app", branch: "fix", path: path})

      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(view, "#workspace-code")

      File.rm_rf!(path)
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      refute has_element?(view, "#workspace-code")

      File.mkdir_p!(path)

      workspace
      |> Ecto.Changeset.change(removed_at: DateTime.utc_now())
      |> Joseph.Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(view, "#workspace", "removed")
      refute has_element?(view, "#workspace-code")
    end

    test "there is no link when the server has no editor", %{conn: conn, task: task} do
      Joseph.EditorUpstream.configure(nil)
      use_workspace(task, %{type: "scratch", path: folder("scratch")})
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      refute has_element?(view, "#workspace-code")
    end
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

  test "a permission request with several arguments is laid out, not printed as JSON", %{
    conn: conn,
    task: task
  } do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          tool_name: "Edit",
          tool_input: %{file_path: "/work/a.ex", old_string: "one", new_string: "two"}
        })
      end)

    [request] = wait_for(fn -> Sessions.open_permissions(task.id) end)
    key = "#{task.id}-#{request.seq}"
    assert has_element?(view, "#permission-#{key}-row-0", "/work/a.ex")
    assert has_element?(view, "#permission-#{key}-row-1", "two")
    refute render(view) =~ "&quot;file_path&quot;"

    view |> element("#deny-#{key}") |> render_click()
    Task.await(asking)
  end

  test "a long command is whole in the panel and in the log, and says what it lacks", %{
    conn: conn,
    task: task
  } do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    script = Enum.map_join(1..60, "\n", &"  echo #{&1}")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          "tool_name" => "shell",
          "tool_input" => %{"command" => script},
          "partial" => true
        })
      end)

    [request] = wait_for(fn -> Sessions.open_permissions(task.id) end)
    card = "#permission-#{task.id}-#{request.seq}"

    # A dialog that the page shows, with the answers outside what scrolls.
    assert has_element?(view, "dialog#{card}[phx-hook=PermissionCard]:not([open])")
    assert has_element?(view, "#{card}-scroll .exact-line", "echo 60")
    assert has_element?(view, "#{card}-notice", "may be missing")
    assert has_element?(view, "#{card} button[data-permission-expand][aria-label]")
    refute has_element?(view, "#{card}-scroll [phx-click]")
    refute has_element?(view, "#{card} [data-permission-expand][phx-click]")

    # The log keeps it after the answer.
    view |> element("#allow-#{task.id}-#{request.seq}") |> render_click()
    Task.await(asking)
    refute has_element?(view, card)
    assert has_element?(view, "#events .exact-line", "echo 60")
  end

  test "a very long command is shown in parts, each line in reach, and in the log when asked", %{
    conn: conn,
    task: task
  } do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    script = Enum.map_join(1..1200, "\n", &"echo #{&1}")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          "tool_name" => "Bash",
          "tool_input" => %{"command" => script},
          "cwd" => "/work/app"
        })
      end)

    [request] = wait_for(fn -> Sessions.open_permissions(task.id) end)
    card = "#permission-#{task.id}-#{request.seq}"
    assert has_element?(view, "div#{card}-slot > dialog#{card}")
    assert has_element?(view, "#{card}-row-0", "/work/app")

    assert has_element?(
             view,
             ~s(#{card}-scroll [data-permission-part="1"][data-permission-parts])
           )

    assert has_element?(view, "#{card}-row-1 dt", "of 1,200")
    assert has_element?(view, "#{card}-scroll .exact-line", ~r/^echo 1$/)
    refute has_element?(view, "#{card}-scroll .exact-line", ~r/^echo 1200$/)

    view |> element("#{card}-pager-end button[title='Last part']") |> render_click()
    assert has_element?(view, "#{card}-scroll .exact-line", ~r/^echo 1200$/)
    refute has_element?(view, "#{card}-scroll .exact-line", ~r/^echo 1$/)
    assert has_element?(view, "#{card}-pager-top button[title='Next part'][disabled]")

    # The log has only a button until it is pressed
    # (`JosephWeb.PermissionPartsComponentTest`).
    refute has_element?(view, "#events .exact-line")
    assert has_element?(view, "#events button", "Show the request (1,201 lines)")

    view |> element("#deny-#{task.id}-#{request.seq}") |> render_click()
    Task.await(asking)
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
    [request] = wait_for(fn -> Sessions.open_permissions(task.id) end)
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

  test "Joseph has a page too", %{conn: conn, coordinator: coordinator} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{coordinator.id}")
    assert has_element?(view, "h1", "Joseph")
    refute has_element?(view, "header", "coordinator")
  end

  test "an unknown session goes back to the dashboard", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/"}}} =
             live(conn, ~p"/sessions/#{Ecto.UUID.generate()}")

    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/sessions/nonsense")
  end

  # Polls for up to five seconds, which only a failing test waits out.
  defp wait_for(fun, attempts \\ 250) do
    case fun.() do
      [] when attempts > 0 ->
        Process.sleep(20)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end
end
