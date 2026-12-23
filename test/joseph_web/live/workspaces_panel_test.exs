defmodule JosephWeb.WorkspacesPanelTest do
  use JosephWeb.ConnCase

  import Ecto.Query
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

  # Opens or closes the overlay, and waits for the list, which is read
  # away from the page.
  defp toggle(view) do
    view |> element("#workspaces-toggle") |> render_click()
    render_async(view)
    view
  end

  # The disclosure button of a repository or the scratch group. It is in
  # the portal, so the event is sent to the component.
  defp expand(view, id) do
    view |> with_target("#workspaces-menu") |> render_click("expand", %{"id" => id})
    view
  end

  defp ids(view, selector),
    do: view |> panel() |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.attribute(&1, "id"))

  test "the header's button opens and closes the overlay on every page", %{conn: conn} do
    for path <- [~p"/"] do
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

    # The OverlayPanel hook registers the panel with the Back stack through
    # the close button it names.
    assert found?(
             view,
             ~s(#workspaces-panel[phx-hook="OverlayPanel"][data-close-button="workspaces-close"])
           )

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
    expand(view, "repo-app")
    # No editor, no links.
    assert found?(view, "#workspace-ws-#{worktree.id}")
    refute found?(view, "#workspace-ws-#{worktree.id}-code")
    refute found?(view, "#workspace-repo-app-code")
    toggle(view)

    Joseph.EditorUpstream.configure("/run/joseph-editor/editor.sock")
    toggle(view)
    expand(view, "repo-app")

    assert found?(
             view,
             ~s(a#workspace-ws-#{worktree.id}-code[href="/code/#{worktree.id}"][target="_blank"][rel="noopener"])
           )

    # An icon alone, whose words say which workspace it opens.
    assert text(view, "#workspace-ws-#{worktree.id}-code") == "Open fix in VS Code"
    assert found?(view, ~s(#workspace-ws-#{worktree.id}-code[title="Open in VS Code"] .sr-only))
    assert found?(view, ~s(a#workspace-repo-app-code[href="/code/repo/app"]))
    assert text(view, "#workspace-repo-app-code") == "Open app in VS Code"
    assert found?(view, "#workspace-repo-app-code .hero-pencil-square-mini")

    # The button is on the right, so it comes last in the focus order,
    # after the disclosure button and the task.
    assert ids(
             view,
             "#workspace-repo-app > .workspaces-row a, #workspace-repo-app > .workspaces-row button"
           ) ==
             [
               ["workspace-repo-app-toggle"],
               ["workspace-repo-app-code"],
               ["workspace-repo-app-terminal"]
             ]
  end

  test "each row has a button that copies an SSH command to open it in a terminal", %{
    conn: conn,
    root: root
  } do
    Application.put_env(:joseph, :ssh_destination, "garth@joseph.example")
    on_exit(fn -> Application.delete_env(:joseph, :ssh_destination) end)

    path = Path.join(root, "it's a $HOME tree")
    File.mkdir_p!(path)
    worktree = Repo.insert!(%Workspace{type: "repo", repo: "app", branch: "fix", path: path})

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    expand(view, "repo-app")

    # It needs no editor: the terminal is the user's own.
    refute found?(view, "#workspace-ws-#{worktree.id}-code")
    button = "button#workspace-ws-#{worktree.id}-terminal"
    assert found?(view, ~s(#{button}[type="button"][title="Open in terminal"]))
    assert text(view, button) == "Open fix in terminal"
    assert found?(view, "#{button} .hero-command-line-mini")

    assert found?(
             view,
             ~s(#{button}[data-copied="SSH command copied. Paste it into your terminal."])
           )

    [command] =
      view |> panel() |> LazyHTML.query(button) |> LazyHTML.attribute("data-copy-command")

    assert command == Joseph.Workspaces.SshCommand.command(path)
    assert "ssh -t garth@joseph.example '" <> _ = command

    # A listed repository's checkout has one too.
    assert found?(view, "button#workspace-repo-app-terminal[data-copy-command]")
  end

  test "each row shows the name, type, git facts, task and size", %{conn: conn, root: root} do
    path = Path.join(root, "wt")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "data.bin"), :binary.copy("x", 300_000))
    named_path = Path.join(root, "notes")
    File.mkdir_p!(named_path)
    File.write!(Path.join(named_path, "notes.bin"), :binary.copy("x", 100_000))
    File.write!(Path.join([root, "app", "readme.bin"]), :binary.copy("x", 20_000))

    named =
      Repo.insert!(%Workspace{type: "named", vault_path: "workspaces/notes", path: named_path})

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

    # Sorted by size before the worktree is shown, the repository counts
    # its checkout alone, which is the smaller.
    eventually(fn -> text(view, "#workspace-ws-#{named.id}-size") =~ "KB" end)
    eventually(fn -> text(view, "#workspace-repo-app-size") =~ "KB" end)
    view |> with_target("#workspaces-menu") |> render_click("sort", %{"by" => "size"})
    assert found?(view, ~s(#workspaces-sort-size[aria-pressed="true"]))

    assert ids(view, "#workspaces-list > li") == [
             ["workspace-ws-#{named.id}"],
             ["workspace-repo-app"]
           ]

    assert text(view, "#workspace-repo-app-size") =~ "at least"

    expand(view, "repo-app")
    assert text(view, "#{row}-name") == "fix-login"
    # Under its repository every row is a worktree on the branch lane, so
    # the kind is said to screen readers only and the lane not at all; the
    # repository and its mode are on the parent's row.
    assert text(view, "#{row}-type") == "worktree"
    assert found?(view, "#{row}-type.sr-only")
    refute found?(view, "#{row}-git")
    assert text(view, "#{row}-path") == path
    assert found?(view, ~s(#{row}-name[title="#{path}"]))

    assert text(view, "#workspace-repo-app-type") == "repo"
    assert text(view, "#workspace-repo-app-git") == "git mode mixed (default lane branch)"

    assert found?(view, ~s(#{row}-task-link[href="/sessions/#{task.id}"]))
    assert text(view, "#{row}-task-link") == "Fix the login"

    # The figure comes from the size server, away from the page, and is
    # drawn when it arrives.
    eventually(fn -> text(view, "#{row}-size") =~ "KB" end)
    refute found?(view, "#{row}-size [data-loading]")
    assert text(view, "#workspaces-total") =~ "in all"
    refute text(view, "#workspaces-total") =~ "at least"

    # With its worktree measured, the repository's total is the larger, so
    # it comes first, and its figure is whole.
    assert ids(view, "#workspaces-list > li") == [
             ["workspace-repo-app"],
             ["workspace-ws-#{named.id}"]
           ]

    refute text(view, "#workspace-repo-app-size") =~ "at least"
    assert text(view, "#workspace-repo-app-sizes") =~ ~r/^Checkout .+ · worktree \d+ KB$/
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

  test "a repository's worktrees are under it, shown and hidden by a disclosure button",
       %{conn: conn, root: root} do
    rows =
      for {branch, day} <- [{"older", 1}, {"newest", 9}, {"middle", 5}] do
        path = Path.join(root, branch)
        File.mkdir_p!(path)

        Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          branch: branch,
          path: path,
          inserted_at: DateTime.new!(Date.new!(2026, 12, day), ~T[10:00:00.000000])
        })
      end

    [older, newest, middle] = rows
    archived = create_session(%{name: "Old work", workspace_id: older.id})

    Repo.update_all(from(s in Joseph.Sessions.Session, where: s.id == ^archived.id),
      set: [status: "archived", updated_at: ~U[2026-11-01 10:00:00.000000Z]]
    )

    scratch = Repo.insert!(%Workspace{type: "scratch", path: Path.join(root, "s")})

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    # One row a workspace, the worktrees out of sight.
    assert ids(view, "#workspaces-list > li") ==
             [["workspace-repo-app"], ["workspace-scratch-areas"]]

    for row <- rows, do: refute(found?(view, "#workspace-ws-#{row.id}"))
    assert text(view, "#workspaces-summary") =~ "2 workspaces"

    button = "button#workspace-repo-app-toggle"
    assert found?(view, ~s|#{button}[aria-expanded="false"]:not([aria-controls])|)
    assert text(view, button) == "3 worktrees"
    refute found?(view, "#workspace-repo-app-children")
    assert text(view, "button#workspace-scratch-areas-toggle") == "1 folder"

    expand(view, "repo-app")

    assert found?(
             view,
             ~s(#{button}[aria-expanded="true"][aria-controls="workspace-repo-app-children"])
           )

    # Newest activity first; the archived task's worktree is dimmed.
    assert ids(view, "#workspace-repo-app-children > li") ==
             Enum.map([newest, middle, older], &["workspace-ws-#{&1.id}"])

    assert found?(view, "#workspace-ws-#{older.id} > [data-archived]")
    refute found?(view, "#workspace-ws-#{newest.id} > [data-archived]")
    refute found?(view, "#workspace-scratch-areas-children")

    # The state stays through a change of sort and a refresh...
    view |> with_target("#workspaces-menu") |> render_click("sort", %{"by" => "size"})
    view |> with_target("#workspaces-menu") |> render_click("refresh", %{})
    assert found?(view, ~s(#{button}[aria-expanded="true"]))
    assert found?(view, "#workspace-ws-#{middle.id}")

    # ...and goes with a second press, or when the overlay closes.
    expand(view, "scratch-areas")
    assert found?(view, "#workspace-scratch-areas-children #workspace-ws-#{scratch.id}")
    expand(view, "repo-app")
    assert found?(view, ~s(#{button}[aria-expanded="false"]))
    refute found?(view, "#workspace-repo-app-children")

    toggle(view)
    toggle(view)
    assert found?(view, ~s(button#workspace-scratch-areas-toggle[aria-expanded="false"]))

    # A name that is no group changes nothing.
    expand(view, "nothing")
    expand(view, "repo-site")
    assert found?(view, ~s(#{button}[aria-expanded="false"]))
  end

  test "only the folders on show are measured: worktrees when their repository is expanded",
       %{conn: conn, root: root} do
    test = self()
    name = :"sizes_#{System.unique_integer([:positive])}"

    measure = fn path ->
      send(test, {:measured, path})
      {:ok, 1024 * 1024, false}
    end

    start_supervised!({Sizes, name: name, measure: measure})
    Application.put_env(:joseph, :workspace_sizes, server: name)
    on_exit(fn -> Application.delete_env(:joseph, :workspace_sizes) end)

    worktrees =
      for n <- 1..3 do
        Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          branch: "b#{n}",
          path: Path.join(root, "b#{n}")
        })
      end

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    app = Path.join(root, "app")
    assert_receive {:measured, ^app}
    refute_receive {:measured, _path}, 100

    eventually(fn -> text(view, "#workspace-repo-app-size") == "at least 1.0 MB" end)

    assert text(view, "#workspace-repo-app-sizes") ==
             "Checkout 1.0 MB · worktrees not measured yet"

    assert text(view, "#workspaces-total") == ", at least 1.0 MB in all"

    expand(view, "repo-app")
    for wt <- worktrees, do: assert_receive({:measured, path} when path == wt.path)

    # The total is the sum, whole once every figure is in.
    eventually(fn -> text(view, "#workspace-repo-app-size") == "4.0 MB" end)
    assert text(view, "#workspace-repo-app-sizes") == "Checkout 1.0 MB · worktrees 3.0 MB"
    assert text(view, "#workspaces-total") == ", 4.0 MB in all"

    # Shown again, the fresh figures are not measured again.
    expand(view, "repo-app")
    expand(view, "repo-app")
    refute_receive {:measured, _path}, 100
  end

  test "a group of more than ten is paged, ten at a time, newest first",
       %{conn: conn, root: root} do
    test = self()
    name = :"sizes_#{System.unique_integer([:positive])}"

    measure = fn path ->
      send(test, {:measured, path})
      {:ok, 1024, false}
    end

    start_supervised!({Sizes, name: name, measure: measure})
    Application.put_env(:joseph, :workspace_sizes, server: name)
    on_exit(fn -> Application.delete_env(:joseph, :workspace_sizes) end)

    # 23 worktrees, wt1 the oldest and wt23 the newest.
    rows =
      for n <- 1..23 do
        Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          branch: "wt#{n}",
          path: Path.join(root, "wt#{n}"),
          inserted_at: DateTime.add(~U[2026-12-01 00:00:00.000000Z], n * 3600, :second)
        })
      end

    newest_first = Enum.reverse(rows)

    page = fn n ->
      newest_first |> Enum.slice(n * 10, 10) |> Enum.map(&["workspace-ws-#{&1.id}"])
    end

    paths = fn n ->
      newest_first |> Enum.slice(n * 10, 10) |> Enum.map(& &1.path) |> Enum.sort()
    end

    measured = fn ->
      Stream.repeatedly(fn ->
        receive do
          {:measured, path} -> path
        after
          100 -> nil
        end
      end)
      |> Enum.take_while(& &1)
      |> Enum.sort()
    end

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert measured.() == [Path.join(root, "app")]

    expand(view, "repo-app")
    assert ids(view, "#workspace-repo-app-children > li") == page.(0)
    assert measured.() == paths.(0)
    assert text(view, "#workspace-repo-app-range") == "1–10 of 23"

    assert found?(
             view,
             ~s|nav#workspace-repo-app-pager[aria-label="Pages of worktrees of app"]|
           )

    assert found?(
             view,
             ~s|button#workspace-repo-app-previous[aria-disabled="true"][aria-label="Previous 10 worktrees of app"]|
           )

    assert found?(
             view,
             ~s|button#workspace-repo-app-next[aria-disabled="false"][aria-label="Next 10 worktrees of app"]|
           )

    # Previous on the first page does nothing.
    page_to = fn to ->
      view
      |> with_target("#workspaces-menu")
      |> render_click("page", %{"id" => "repo-app", "to" => to})
    end

    page_to.("previous")
    assert text(view, "#workspace-repo-app-range") == "1–10 of 23"

    page_to.("next")
    assert ids(view, "#workspace-repo-app-children > li") == page.(1)
    assert text(view, "#workspace-repo-app-range") == "11–20 of 23"
    assert measured.() == paths.(1)
    assert found?(view, ~s|#workspace-repo-app-previous[aria-disabled="false"]|)

    page_to.("next")
    assert ids(view, "#workspace-repo-app-children > li") == page.(2)
    assert text(view, "#workspace-repo-app-range") == "21–23 of 23"
    assert measured.() == paths.(2)
    assert found?(view, ~s|#workspace-repo-app-next[aria-disabled="true"]|)

    # Next on the last page does nothing; the page stays through a collapse.
    page_to.("next")
    assert text(view, "#workspace-repo-app-range") == "21–23 of 23"
    expand(view, "repo-app")
    expand(view, "repo-app")
    assert text(view, "#workspace-repo-app-range") == "21–23 of 23"

    page_to.("previous")
    assert text(view, "#workspace-repo-app-range") == "11–20 of 23"
    # Those figures are fresh, so nothing is measured again.
    assert measured.() == []

    # Ten or fewer have no pager.
    toggle(view)
    toggle(view)
    expand(view, "scratch-areas")
    refute found?(view, "#workspace-scratch-areas-pager")
  end

  test "parts_line/2 says how much of a repository is measured" do
    entry = %{children: [%{}, %{}, %{}]}

    assert WorkspacesComponent.parts_line(entry, %{own: nil, children: nil, children_measured: 0}) ==
             "Checkout not measured yet · worktrees not measured yet"

    assert WorkspacesComponent.parts_line(entry, %{
             own: 2048,
             children: 1024,
             children_measured: 1
           }) == "Checkout 2.0 KB · worktrees 1.0 KB (1 of 3 measured)"
  end

  test "a child's git facts leave out what its repository's row says" do
    worktree = %{kind: :worktree, name: "fix", lane: "branch", branch: "fix"}
    assert WorkspacesComponent.nested_git_line(worktree) == ""

    assert WorkspacesComponent.nested_git_line(%{worktree | branch: "task/fix"}) ==
             "on task/fix"

    clone = %{kind: :clone, name: "app", lane: "direct", branch: "main"}
    assert WorkspacesComponent.nested_git_line(clone) == "direct lane · on main"
  end

  test "range_label/3 gives the range of a page" do
    assert WorkspacesComponent.range_label(11, 20, 178) == "11–20 of 178"
    assert WorkspacesComponent.range_label(21, 21, 21) == "21 of 21"
  end

  test "size_label/1 writes sizes for a person" do
    assert WorkspacesComponent.size_label(0) == "0 B"
    assert WorkspacesComponent.size_label(1023) == "1023 B"
    assert WorkspacesComponent.size_label(1536) == "1.5 KB"
    assert WorkspacesComponent.size_label(200 * 1024 * 1024) == "200 MB"
    assert WorkspacesComponent.size_label(3 * 1024 * 1024 * 1024) == "3.0 GB"
  end
end
