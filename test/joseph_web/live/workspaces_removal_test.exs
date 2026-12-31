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
    %{kept: kept, tree: tree}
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
