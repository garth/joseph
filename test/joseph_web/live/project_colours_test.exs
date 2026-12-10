defmodule JosephWeb.ProjectColoursTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers, only: [create_session: 1]

  alias Joseph.Coordinator
  alias Joseph.Projects
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace
  alias JosephWeb.JosephComponents

  setup do
    Application.put_env(:joseph, :repos, %{"app" => "/nowhere/app", "site" => "/nowhere/site"})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(Joseph.Paths.get(:config))
    end)

    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: Sessions.get_session(coordinator.id)}
  end

  # A task in a worktree of `repo`, made without git.
  defp task_in(repo, name) do
    workspace =
      Repo.insert!(%Workspace{type: "repo", repo: repo, branch: name, path: "/nowhere/worktree"})

    create_session(%{name: name, workspace_id: workspace.id})
  end

  defp bar(name), do: "--project-bar: linear-gradient(to bottom, #{colour(name)} 0.0% 100.0%)"
  defp colour(name), do: "var(--project-#{Projects.colour(name)})"

  test "tasks of one project share a colour, and another project has another", %{conn: conn} do
    one = task_in("app", "one")
    two = task_in("app", "two")
    other = task_in("site", "other")
    scratch = create_session(%{name: "loose"})

    refute Projects.colour("app") == Projects.colour("site")

    {:ok, view, _html} = live(conn, ~p"/")

    for task <- [one, two] do
      assert has_element?(view, ~s(#task-#{task.id}.project-bar[data-project="app"]))
      assert has_element?(view, ~s(#task-#{task.id}[style="#{bar("app")}"]))
      assert has_element?(view, ~s(#task-#{task.id}[title="Project: app"]))
      # The name is there to read beside the colour.
      assert has_element?(view, "#task-#{task.id}", "app · #{task.name}")
    end

    assert has_element?(view, ~s(#task-#{other.id}[style="#{bar("site")}"]))

    # A task with no project has the grey edge, which needs no style.
    assert has_element?(view, ~s|#task-#{scratch.id}.project-bar[style=""]:not([data-project])|)
  end

  test "a message from Joseph has the colour and the name of its project",
       %{conn: conn, coordinator: coordinator} do
    task = task_in("app", "one")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#message-form", message: %{body: "Hello"}) |> render_submit()
    {:ok, none} = Tasks.notify_user(coordinator, "About nothing.", [])
    {:ok, one} = Tasks.notify_user(coordinator, "About the app.", [task.id])
    {:ok, both} = Tasks.notify_user(coordinator, "About both.", ["site", "app"])

    assert has_element?(
             view,
             ~s(#messages-#{one.seq} .project-bar[data-projects="app"][style="#{bar("app")}"])
           )

    assert has_element?(view, ~s(#messages-#{one.seq}-projects [data-project="app"]), "app")

    assert has_element?(view, ~s(#messages-#{none.seq} .project-bar[style=""]))
    refute has_element?(view, "#messages-#{none.seq}-projects")

    # A message about two projects has a band for each, and both names.
    assert has_element?(view, ~s(#messages-#{both.seq} .project-bar[data-projects="site app"]))
    assert view |> element("#messages-#{both.seq} .project-bar") |> render() =~ colour("site")
    assert has_element?(view, ~s(#messages-#{both.seq}-projects [data-project="site"]), "site")
    assert has_element?(view, ~s(#messages-#{both.seq}-projects [data-project="app"]), "app")

    # The user's own message is as it was.
    refute has_element?(view, "#messages .glass-accent-fill.project-bar")

    # A message from Joseph has an outline, and the user's own has none.
    assert has_element?(view, "#messages-#{one.seq} .project-bar.ring-1")

    # On the right edge, with the small corner at the bottom left, as the
    # user's own messages have it at the bottom right.
    assert has_element?(view, "#messages-#{one.seq} .project-bar.project-bar-end")
    assert has_element?(view, "#messages-#{one.seq} .project-bar.rounded-bl-md")
    refute has_element?(view, "#task-#{task.id}.project-bar-end")
    assert has_element?(view, "#messages-#{none.seq} .project-bar.ring-1")
    refute has_element?(view, "#messages .glass-accent-fill.ring-1")

    # The colours are in the log, so a reload shows the same.
    {:ok, again, _html} = live(conn, ~p"/")
    assert has_element?(again, ~s(#messages-#{one.seq} .project-bar[style="#{bar("app")}"]))
  end

  test "a message stored before messages had projects is grey",
       %{conn: conn, coordinator: coordinator} do
    {:ok, old} =
      Sessions.append_event(coordinator.id, %{
        type: "user_notified",
        payload: %{message: "From before."}
      })

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s(#messages-#{old.seq} .project-bar[style=""]), "From before.")
  end

  test "a task's own page has its project's colour on the header", %{conn: conn} do
    task = task_in("app", "one")
    scratch = create_session(%{name: "loose"})

    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert has_element?(view, ~s(#session-header.project-bar[style="#{bar("app")}"]))
    assert has_element?(view, "#workspace", "app · one")

    {:ok, view, _html} = live(conn, ~p"/sessions/#{scratch.id}")
    assert has_element?(view, ~s|#session-header:not(.project-bar)[style=""]|)
  end

  test "several projects share the edge in equal bands, four at most" do
    assert JosephComponents.project_bar_style(nil) == nil
    assert JosephComponents.project_bar_style([]) == nil
    assert JosephComponents.project_bar_style("app") == bar("app")

    assert JosephComponents.project_bar_style(["app", "site", "app"]) ==
             "--project-bar: linear-gradient(to bottom, " <>
               "#{colour("app")} 0.0% 50.0%, #{colour("site")} 50.0% 100.0%)"

    many = for n <- 1..30, do: "workspace-#{n}"
    style = JosephComponents.project_bar_style(many)
    assert length(String.split(style, "var(--project-")) == 5

    assert JosephComponents.project_title(["app", "site"]) == "Projects: app, site"
  end
end
