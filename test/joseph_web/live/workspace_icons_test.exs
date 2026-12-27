defmodule JosephWeb.WorkspaceIconsTest do
  use JosephWeb.ConnCase

  import Joseph.ImageFixtures
  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Repo
  alias Joseph.Workspaces.{Icons, Workspace}

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-wsicons-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "app"))
    File.mkdir_p!(Path.join(root, "wt"))
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(root)
    end)

    worktree =
      Repo.insert!(%Workspace{
        type: "repo",
        repo: "app",
        lane: "branch",
        branch: "fix-login",
        path: Path.join(root, "wt")
      })

    task = running_session(%{name: "fix-login", workspace_id: worktree.id})
    %{task: task, worktree: worktree}
  end

  defp panel(view) do
    view
    |> element("#workspaces-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp icon_src(view, selector) do
    case view |> panel() |> LazyHTML.query(selector) |> LazyHTML.attribute("src") do
      [src] -> src
      [] -> nil
    end
  end

  test "a task card shows the generic icon until its project has one, then the icon",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/")
    card = "#task-#{task.id}"

    assert has_element?(
             view,
             "#{card} span#task-#{task.id}-icon.hero-chat-bubble-left-right-mini"
           )

    refute has_element?(view, "#{card} img[data-workspace-icon]")

    {:ok, icon} = Icons.set("repo", "app", png(32, 32), "test")
    version = binary_part(icon.sha256, 0, 16)

    # The page hears of the change and draws the card again.
    assert has_element?(
             view,
             ~s(#{card} img#task-#{task.id}-icon[src="/workspace-icons/repo/app?v=#{version}"][alt=""])
           )

    refute has_element?(view, "#{card} .hero-chat-bubble-left-right-mini")

    {:ok, _} = Icons.clear("repo", "app")
    assert has_element?(view, "#{card} .hero-chat-bubble-left-right-mini")
  end

  test "the task page shows the icon beside its name and on its workspace line",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#session-icon")
    assert has_element?(view, "#workspace span#workspace-icon.hero-folder-mini")

    {:ok, _} = Icons.set("repo", "app", png(32, 32), "test")

    assert has_element?(view, ~s(h1 img#session-icon[src^="/workspace-icons/repo/app?v="]))

    assert has_element?(
             view,
             ~s(#workspace img#workspace-icon[src^="/workspace-icons/repo/app?v="])
           )

    refute has_element?(view, "#workspace .hero-folder-mini")
  end

  test "the workspaces list shows a repository's and a named workspace's icons",
       %{conn: conn, worktree: worktree} do
    named =
      Repo.insert!(%Workspace{
        type: "named",
        vault_path: "workspaces/notes",
        path: Path.join(System.tmp_dir!(), "joseph-wsicons-notes")
      })

    {:ok, _} = Icons.set("repo", "app", png(32, 32), "test")

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#workspaces-toggle") |> render_click()
    render_async(view)

    assert icon_src(view, "img#workspace-repo-app-icon") =~ "/workspace-icons/repo/app?v="
    assert icon_src(view, "#workspace-ws-#{named.id}-icon") == nil

    assert view
           |> panel()
           |> LazyHTML.query("span#workspace-ws-#{named.id}-icon.hero-bookmark")
           |> Enum.any?()

    # A worktree keeps the generic icon of its kind under the repository.
    view |> with_target("#workspaces-menu") |> render_click("expand", %{"id" => "repo-app"})

    assert view
           |> panel()
           |> LazyHTML.query("span#workspace-ws-#{worktree.id}-icon")
           |> Enum.any?()
  end

  test "an open workspaces list shows an icon set, changed or cleared meanwhile",
       %{conn: conn, task: task} do
    for path <- [~p"/", ~p"/sessions/#{task.id}"] do
      {:ok, view, _html} = live(conn, path)
      view |> element("#workspaces-toggle") |> render_click()
      render_async(view)
      assert icon_src(view, "img#workspace-repo-app-icon") == nil

      {:ok, _} = Icons.set("repo", "app", png(32, 32), "test")
      _ = render(view)
      render_async(view)
      first = icon_src(view, "img#workspace-repo-app-icon")
      assert first =~ "/workspace-icons/repo/app"

      {:ok, _} = Icons.set("repo", "app", png(24, 24), "test")
      _ = render(view)
      render_async(view)
      second = icon_src(view, "img#workspace-repo-app-icon")
      assert second =~ "/workspace-icons/repo/app" and second != first

      {:ok, _} = Icons.clear("repo", "app")
      _ = render(view)
      render_async(view)
      assert icon_src(view, "img#workspace-repo-app-icon") == nil
    end
  end

  test "a named workspace's icon shows on its task's card, its page and in the list",
       %{conn: conn} do
    named =
      Repo.insert!(%Workspace{
        type: "named",
        vault_path: "workspaces/notes/site",
        path: Path.join(System.tmp_dir!(), "joseph-wsicons-site")
      })

    task = running_session(%{name: "write-notes", workspace_id: named.id})
    {:ok, icon} = Icons.set("named", "notes/site", png(32, 32), "test")
    src = "/workspace-icons/named/notes/site?v=#{binary_part(icon.sha256, 0, 16)}"

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s(#task-#{task.id} img#task-#{task.id}-icon[src="#{src}"]))

    view |> element("#workspaces-toggle") |> render_click()
    render_async(view)
    assert icon_src(view, "img#workspace-ws-#{named.id}-icon") == src

    {:ok, page, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert has_element?(page, ~s(h1 img#session-icon[src="#{src}"]))
    assert has_element?(page, ~s(#workspace img#workspace-icon[src="#{src}"]))
  end
end
