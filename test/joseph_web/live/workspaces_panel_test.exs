defmodule JosephWeb.WorkspacesPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Repo
  alias Joseph.Workspaces.{Sizes, Workspace}
  alias JosephWeb.WorkspacesComponent

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-wspanel-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "app"))
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  # What the overlay's portal holds: LiveViewTest cannot look inside a
  # portal with element/2, so it is rendered and unwrapped.
  defp panel(view) do
    view
    |> element("#workspaces-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found?(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector),
    do:
      view
      |> panel()
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("it never showed")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp toggle(view) do
    view |> element("#workspaces-toggle") |> render_click()
    view
  end

  test "the header's button opens and closes the overlay on every page", %{conn: conn} do
    for path <- [~p"/", ~p"/memory", ~p"/settings"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               ~s(#workspaces-toggle[aria-expanded="false"][aria-haspopup="dialog"][aria-label="Workspaces"][title="Workspaces"])
             )

      refute found?(view, "#workspaces-panel")

      toggle(view)

      assert has_element?(
               view,
               ~s(#workspaces-toggle[aria-expanded="true"][aria-controls="workspaces-panel"])
             )

      assert found?(
               view,
               ~s(#workspaces-panel[role="dialog"][aria-labelledby="workspaces-title"])
             )

      assert found?(view, "#workspaces-panel > #workspaces-head #workspaces-title")
      assert found?(view, "#workspaces-panel > #workspaces-body #workspace-repo-app")

      toggle(view)
      refute found?(view, "#workspaces-panel")
    end
  end

  test "the button sits beside the widgets button", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#widgets-menu + #workspaces-menu #workspaces-toggle")
  end

  test "Esc and the close button close it, and workspaces=1 opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?workspaces=1")
    render(view)
    assert found?(view, "#workspaces-panel")

    assert has_element?(view, ~s(#workspaces-menu[phx-key="Escape"]))
    view |> element("#workspaces-menu") |> render_keydown(%{"key" => "Escape"})
    refute found?(view, "#workspaces-panel")
    refute has_element?(view, "#workspaces-menu[phx-window-keydown]")

    toggle(view)
    assert found?(view, ~s(#workspaces-close[aria-label="Close workspaces"]))
    view |> with_target("#workspaces-menu") |> render_click("close", %{})
    refute found?(view, "#workspaces-panel")
  end

  test "the phone's menu opens the same overlay", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    html = view |> element("#menu-workspaces") |> render()
    assert html =~ "&quot;event&quot;:&quot;open&quot;"
    assert html =~ "#workspaces-menu"

    view |> with_target("#workspaces-menu") |> render_click("open", %{})
    assert found?(view, "#workspaces-panel")
  end

  test "each row has a link that opens it in the editor, when the server has one", %{
    conn: conn,
    root: root
  } do
    path = Path.join(root, "wt")
    File.mkdir_p!(path)
    worktree = Repo.insert!(%Workspace{type: "repo", repo: "app", branch: "fix", path: path})

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    # No editor, no links.
    assert found?(view, "#workspace-ws-#{worktree.id}")
    refute found?(view, "#workspace-ws-#{worktree.id}-code")
    refute found?(view, "#workspace-repo-app-code")
    toggle(view)

    Joseph.EditorUpstream.configure("/run/joseph-editor/editor.sock")
    toggle(view)

    assert found?(
             view,
             ~s(a#workspace-ws-#{worktree.id}-code[href="/code/#{worktree.id}"][target="_blank"][rel="noopener"])
           )

    assert text(view, "#workspace-ws-#{worktree.id}-code") == "Open in VS Code"
    assert found?(view, ~s(a#workspace-repo-app-code[href="/code/repo/app"]))
  end

  test "each row shows the name, type, git facts, task and size", %{conn: conn, root: root} do
    path = Path.join(root, "wt")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "data.bin"), :binary.copy("x", 300_000))

    worktree =
      Repo.insert!(%Workspace{
        type: "repo",
        repo: "app",
        lane: "branch",
        branch: "fix-login",
        path: path
      })

    task = create_session(%{name: "Fix the login", workspace_id: worktree.id})
    row = "#workspace-ws-#{worktree.id}"

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert text(view, "#{row}-name") == "fix-login"
    assert text(view, "#{row}-type") == "worktree"

    assert text(view, "#{row}-git") ==
             "app · branch lane · git mode mixed (default lane branch)"

    assert text(view, "#workspace-repo-app-type") == "repo"
    assert text(view, "#workspace-repo-app-git") == "git mode mixed (default lane branch)"

    assert found?(view, ~s(#{row}-task-link[href="/sessions/#{task.id}"]))
    assert text(view, "#{row}-task-link") == "Fix the login"

    # The figure comes from the size server, away from the page, and is
    # drawn when it arrives.
    eventually(fn -> text(view, "#{row}-size") =~ "KB" end)
    refute found?(view, "#{row}-size [data-loading]")
    assert text(view, "#workspaces-total") =~ "in all"

    # Sorting by size puts the biggest first.
    view |> with_target("#workspaces-menu") |> render_click("sort", %{"by" => "size"})
    assert found?(view, ~s(#workspaces-sort-size[aria-pressed="true"]))
    first = view |> panel() |> LazyHTML.query("#workspaces-list > li") |> Enum.at(0)
    assert LazyHTML.attribute(first, "id") == ["workspace-ws-#{worktree.id}"]
  end

  test "the direct lane shows on the repository's row, not as a row of its own",
       %{conn: conn, root: root} do
    direct =
      Repo.insert!(%Workspace{
        type: "repo",
        repo: "app",
        lane: "direct",
        branch: "main",
        path: Path.join(root, "app")
      })

    task = create_session(%{name: "Log an entry", workspace_id: direct.id})

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    refute found?(view, "#workspace-ws-#{direct.id}")
    assert view |> panel() |> LazyHTML.query("#workspaces-list > li") |> Enum.count() == 1

    assert text(view, "#workspace-repo-app-git") ==
             "git mode mixed (default lane branch) · direct lane on main"

    assert found?(view, ~s(#workspace-repo-app-task-link[href="/sessions/#{task.id}"]))
    assert text(view, "#workspace-repo-app-task") =~ "Last used by"
  end

  test "a row waiting for its figure shows that it is measuring", %{conn: conn, root: root} do
    # A size server of the test's own, whose measurements wait for a word.
    test = self()
    name = :"sizes_#{System.unique_integer([:positive])}"

    measure = fn path ->
      send(test, {:measuring, path, self()})

      receive do
        :go -> {:ok, 5 * 1024 * 1024, true}
      end
    end

    start_supervised!({Sizes, name: name, measure: measure})
    Application.put_env(:joseph, :workspace_sizes, server: name)
    on_exit(fn -> Application.delete_env(:joseph, :workspace_sizes) end)

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    app = Path.join(root, "app")
    assert_receive {:measuring, ^app, pid}
    assert found?(view, "#workspace-repo-app-size [data-loading]")
    assert text(view, "#workspaces-pending") =~ "1 still measuring"

    send(pid, :go)
    eventually(fn -> not found?(view, "#workspace-repo-app-size [data-loading]") end)
    assert text(view, "#workspace-repo-app-size") == "at least 5.0 MB"
    refute found?(view, "#workspaces-pending")

    # Opened again, a fresh figure is shown at once and not measured again.
    toggle(view)
    toggle(view)
    refute_receive {:measuring, _path, _pid}, 50
    assert text(view, "#workspace-repo-app-size") == "at least 5.0 MB"

    # Measure again asks for every figure, keeping the old one meanwhile.
    view |> with_target("#workspaces-menu") |> render_click("refresh", %{})
    assert_receive {:measuring, ^app, pid}
    assert text(view, "#workspace-repo-app-size") =~ "5.0 MB"
    send(pid, :go)
  end

  test "size_label/1 writes sizes for a person" do
    assert WorkspacesComponent.size_label(0) == "0 B"
    assert WorkspacesComponent.size_label(1023) == "1023 B"
    assert WorkspacesComponent.size_label(1536) == "1.5 KB"
    assert WorkspacesComponent.size_label(200 * 1024 * 1024) == "200 MB"
    assert WorkspacesComponent.size_label(3 * 1024 * 1024 * 1024) == "3.0 GB"
  end
end
