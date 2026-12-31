defmodule JosephWeb.WorkspacesRemovalTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers
  import JosephWeb.OverlayHelpers

  alias Joseph.SandboxHelpers
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Copy

  @moduletag :bwrap

  setup do
    stop_sessions_on_exit()
    base = Path.join(System.tmp_dir!(), "joseph-removal-#{System.unique_integer([:positive])}")
    source = Path.join(base, "source")
    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    File.write!(Path.join(source, "a.txt"), "one\n")
    git!(source, ["add", "a.txt"])
    git!(source, ["commit", "--quiet", "-m", "first"])

    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, SandboxHelpers.bwrap())
    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      Application.delete_env(:joseph, :repos)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Copy.root())
    end)

    {:ok, kept} = Workspaces.create(%{type: "repo", repo: "app", branch: "task"}, sandbox: true)
    {:ok, tree} = Workspaces.create(%{type: "repo", repo: "app", branch: "tree"})
    File.write!(Path.join(kept.path, "draft.txt"), "x\n")
    %{kept: kept, tree: tree, base: base}
  end

  # Has `script` run before each look at a repository that was moved aside
  # to be deleted, which is the last thing before the deletion.
  defp before_deletion(base, script) do
    jail = Path.join(base, "jail")

    File.write!(jail, """
    #!/bin/sh
    case "$*" in *"/.removing/"*) #{script} ;; esac
    exec #{SandboxHelpers.bwrap()} "$@"
    """)

    File.chmod!(jail, 0o700)
    Application.put_env(:joseph, :git_jail, jail)
  end

  defp wait_until(check, tries \\ 250) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("waited in vain")
      true -> Process.sleep(20) && wait_until(check, tries - 1)
    end
  end

  defp git!(dir, args) do
    args = ["-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com" | args]
    {output, 0} = System.cmd("git", args, stderr_to_stdout: true)
    String.trim(output)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#workspaces-toggle") |> render_click()
    render_async(view)
    act(view, "expand", %{"id" => "repo-app"})
  end

  defp act(view, event, params) do
    push_to(view, "#workspaces-menu", event, params)
    render_async(view, 5_000)
    view
  end

  test "a kept repository goes after the user has seen what goes with it", context do
    %{conn: conn, kept: kept, tree: tree} = context
    view = open(conn)
    id = "ws-" <> kept.id
    row = "#workspace-" <> id

    assert found?(view, "workspaces", "#workspace-ws-#{tree.id}")
    refute found?(view, "workspaces", "#workspace-ws-#{tree.id}-remove")
    assert found?(view, "workspaces", row <> "-remove")
    refute found?(view, "workspaces", row <> "-removal")

    # With nothing shown yet there is nothing to agree to.
    act(view, "remove", %{"id" => id})
    assert File.dir?(kept.path)

    act(view, "removal", %{"id" => id})
    assert text(view, "workspaces", row <> "-loss") =~ "draft.txt"

    # Every name is there, however many there are.
    for n <- 1..5, do: File.write!(Path.join(kept.path, "note-#{n}.txt"), "x\n")
    act(view, "removal", %{"id" => id})
    for n <- 1..5, do: assert(text(view, "workspaces", row <> "-loss") =~ "note-#{n}.txt")
    assert text(view, "workspaces", row <> "-loss") =~ "changes that are not committed (6)"
    act(view, "keep", %{})
    refute found?(view, "workspaces", row <> "-removal")
    assert File.dir?(kept.path)

    act(view, "removal", %{"id" => id})
    File.write!(Path.join(kept.path, "more.txt"), "x\n")
    act(view, "remove", %{"id" => id})
    assert text(view, "workspaces", row <> "-loss") =~ "more.txt"
    assert text(view, "workspaces", row <> "-loss") =~ "Nothing was removed"
    assert File.dir?(kept.path)

    act(view, "remove", %{"id" => id})
    # The list is read again once the removal is over.
    render_async(view, 5_000)
    refute File.exists?(kept.path)
    refute found?(view, "workspaces", row)
    assert text(view, "workspaces", "#workspaces-status") =~ "task was removed"
    assert File.dir?(tree.path)
  end

  test "a removal that stopped half way says so, and why", context do
    %{conn: conn, kept: kept, base: base} = context
    view = open(conn)
    id = "ws-" <> kept.id
    act(view, "removal", %{"id" => id})

    # The files can go, but not the folder they are in.
    shut = Path.join([Copy.root(), ".removing", "app"])
    on_exit(fn -> File.chmod(shut, 0o700) end)
    before_deletion(base, "chmod 500 '#{shut}'")
    act(view, "remove", %{"id" => id})
    File.chmod!(shut, 0o700)

    said = text(view, "workspaces", "#workspaces-status")
    assert said =~ "The removal was only partly done: some of its files may already be gone"
    assert said =~ "permission denied"
    refute said =~ "Nothing was removed"
  end

  test "what came of a removal is said, whatever is pressed while it runs", context do
    %{conn: conn, kept: kept, base: base} = context
    {:ok, other} = Workspaces.create(%{type: "repo", repo: "app", branch: "other"}, sandbox: true)
    view = open(conn)
    go = Path.join(base, "go")
    before_deletion(base, "while [ ! -e '#{go}' ]; do sleep 0.05; done")
    [first, second] = for workspace <- [kept, other], do: "ws-" <> workspace.id

    act(view, "removal", %{"id" => first})
    push_to(view, "#workspaces-menu", "remove", %{"id" => first})
    assert found?(view, "workspaces", "#workspace-#{second}-remove[disabled]")
    assert found?(view, "workspaces", "#workspace-#{first}-keep[disabled]")
    push_to(view, "#workspaces-menu", "removal", %{"id" => second})
    push_to(view, "#workspaces-menu", "keep")
    assert found?(view, "workspaces", "#workspace-#{first}-removal")
    refute found?(view, "workspaces", "#workspace-#{second}-removal")

    File.touch!(go)
    render_async(view, 5_000)
    render_async(view, 5_000)
    assert text(view, "workspaces", "#workspaces-status") =~ "task was removed"
    refute File.exists?(kept.path)

    # The same when the overlay is closed before it is over.
    File.rm!(go)
    act(view, "removal", %{"id" => second})
    push_to(view, "#workspaces-menu", "remove", %{"id" => second})
    push_to(view, "#workspaces-menu", "close")
    File.touch!(go)
    render_async(view, 5_000)
    push_to(view, "#workspaces-menu", "open")
    render_async(view, 5_000)
    assert text(view, "workspaces", "#workspaces-status") =~ "other was removed"
  end

  test "a removal that stopped for a change says so when the overlay opens again", context do
    %{conn: conn, kept: kept, base: base} = context
    view = open(conn)
    go = Path.join(base, "go")
    late = Path.join([Copy.root(), ".removing", "app", Path.basename(kept.path), "late.txt"])
    before_deletion(base, "while [ ! -e '#{go}' ]; do sleep 0.05; done; echo x > '#{late}'")
    id = "ws-" <> kept.id

    act(view, "removal", %{"id" => id})
    push_to(view, "#workspaces-menu", "remove", %{"id" => id})
    push_to(view, "#workspaces-menu", "close")
    File.touch!(go)
    render_async(view, 5_000)
    push_to(view, "#workspaces-menu", "open")
    render_async(view, 5_000)

    said = text(view, "workspaces", "#workspaces-status")
    assert said =~ "Nothing was removed: something in the repository has changed"
    assert File.exists?(Path.join(kept.path, "late.txt"))
  end

  test "two pages that remove the same repository do it once", context do
    %{conn: conn, kept: kept, base: base} = context
    [first, second] = [open(conn), open(conn)]
    go = Path.join(base, "go")
    before_deletion(base, "while [ ! -e '#{go}' ]; do sleep 0.05; done")
    id = "ws-" <> kept.id

    for view <- [first, second], do: act(view, "removal", %{"id" => id})

    for view <- [first, second],
        do: push_to(view, "#workspaces-menu", "remove", %{"id" => id})

    File.touch!(go)
    for view <- [first, second], _ <- 1..2, do: render_async(view, 5_000)

    said = for view <- [first, second], do: text(view, "workspaces", "#workspaces-status")
    assert Enum.count(said, &(&1 =~ "task was removed")) == 1
    assert Enum.count(said, &(&1 =~ "the workspace is gone already")) == 1
    refute File.exists?(kept.path)
  end

  test "a removal goes on when the page that began it goes", context do
    %{conn: conn, kept: kept, base: base} = context
    view = open(conn)
    [go, began] = for name <- ~w(go began), do: Path.join(base, name)
    before_deletion(base, "touch '#{began}'; while [ ! -e '#{go}' ]; do sleep 0.05; done")
    id = "ws-" <> kept.id
    act(view, "removal", %{"id" => id})
    push_to(view, "#workspaces-menu", "remove", %{"id" => id})
    wait_until(fn -> File.exists?(began) end)

    Process.flag(:trap_exit, true)
    ref = Process.monitor(view.pid)
    Process.exit(view.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    File.touch!(go)

    wait_until(fn -> Workspaces.get(kept.id).removed_at != nil end)
    refute File.exists?(kept.path)
  end

  test "the box says when the server could not read all of it", %{conn: conn, kept: kept} do
    view = open(conn)
    id = "ws-" <> kept.id
    row = "#workspace-" <> id
    git!(kept.path, ["branch", "-m", "task", "renamed"])

    act(view, "removal", %{"id" => id})
    assert text(view, "workspaces", row <> "-loss") =~ "refs/heads/renamed"
    refute found?(view, "workspaces", row <> "-unread")

    File.write!(Path.join(kept.path, ".git/packed-refs"), "not a list of refs\n")
    act(view, "removal", %{"id" => id})
    assert text(view, "workspaces", row <> "-loss") =~ "draft.txt"
    assert text(view, "workspaces", row <> "-unread") =~ "could not list the branches"

    # Removing it takes a step of its own, and the server asks for it too.
    refute found?(view, "workspaces", row <> "-discard")
    act(view, "remove", %{"id" => id})
    assert File.dir?(kept.path)
    act(view, "removal", %{"id" => id})
    act(view, "unknown", %{"id" => id})
    refute found?(view, "workspaces", row <> "-unknown")
    assert found?(view, "workspaces", row <> "-discard")

    # What changed since has to be agreed to afresh.
    File.write!(Path.join(kept.path, "more.txt"), "x\n")
    act(view, "remove", %{"id" => id})
    assert found?(view, "workspaces", row <> "-unknown")
    refute found?(view, "workspaces", row <> "-discard")

    act(view, "unknown", %{"id" => id})
    act(view, "remove", %{"id" => id})
    refute File.exists?(kept.path)
  end

  test "a repository that a task uses has no button, and none that is made up works", context do
    %{conn: conn, kept: kept, tree: tree} = context
    running_session(%{workspace_id: kept.id})
    view = open(conn)
    refute found?(view, "workspaces", "#workspace-ws-#{kept.id}-remove")

    for id <- ["ws-" <> kept.id, "ws-" <> tree.id, "ws-none", "repo-app"] do
      act(view, "removal", %{"id" => id})
      act(view, "remove", %{"id" => id})
    end

    assert File.dir?(kept.path)
    assert File.dir?(tree.path)
  end
end
