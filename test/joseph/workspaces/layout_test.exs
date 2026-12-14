defmodule Joseph.Workspaces.LayoutTest do
  # The one-off move of task worktrees from `<workspaces>/<repo>/<name>` to
  # `<workspaces>/<repo>/worktrees/<name>`, on real git repositories in the
  # temporary directory: a bare remote and the listed checkout.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Layout, Workspace}

  setup do
    stop_sessions_on_exit()

    base =
      Path.join(System.tmp_dir!(), "joseph-test/layout-#{System.unique_integer([:positive])}")

    remote = Path.join(base, "remote.git")
    source = Path.join(base, "source")

    File.mkdir_p!(base)
    git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(base, ["clone", "--quiet", remote, source])
    identify(source)
    git!(source, ["checkout", "--quiet", "-b", "main"])
    File.write!(Path.join(source, "README.md"), "hello\n")
    git!(source, ["add", "README.md"])
    git!(source, ["commit", "--quiet", "-m", "first"])
    git!(source, ["push", "--quiet", "-u", "origin", "main"])
    git!(source, ["remote", "set-head", "origin", "main"])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
    end)

    %{base: base, remote: remote, source: source}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp identify(dir) do
    git!(dir, ["config", "user.name", "Test"])
    git!(dir, ["config", "user.email", "test@example.com"])
  end

  # A task worktree as the old code made it, with its row and a finished
  # session that used it.
  defp flat_worktree(source, branch) do
    name = branch <> "-" <> String.slice(Ecto.UUID.generate(), 0, 8)
    path = Path.join([Paths.get(:workspaces), "app", name])
    File.mkdir_p!(Path.dirname(path))
    git!(source, ["worktree", "add", "--quiet", "-b", branch, path])

    workspace = Repo.insert!(%Workspace{type: "repo", repo: "app", branch: branch, path: path})
    session = finished_session(workspace)
    {workspace, session}
  end

  defp finished_session(workspace) do
    session = create_session(%{name: "earlier", workspace_id: workspace.id})
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, _} = Sessions.set_status(session.id, "running")
    {:ok, session} = Sessions.set_status(session.id, "completed")
    session
  end

  defp target(workspace),
    do: Path.join(Workspaces.worktrees_dir("app"), Path.basename(workspace.path))

  defp listed(source) do
    source
    |> git!(["worktree", "list", "--porcelain"])
    |> String.split("\n")
  end

  defp events(session, type) do
    for %{type: ^type, payload: payload} <- Sessions.list_events(session.id), do: payload
  end

  test "moves a flat worktree into worktrees/ and updates its row", %{source: source} do
    {workspace, session} = flat_worktree(source, "fix-login")
    from = workspace.path
    to = target(workspace)
    File.write!(Path.join(from, "work.txt"), "kept\n")

    assert %{moved: [moved], skipped: [], direct: []} = Layout.relocate()
    assert moved == %{id: workspace.id, repo: "app", from: from, to: to}

    assert Workspaces.get(workspace.id).path == to
    refute File.exists?(from)
    assert File.read!(Path.join(to, "work.txt")) == "kept\n"
    assert git!(to, ["status", "--porcelain"]) =~ "work.txt"
    assert git!(to, ["branch", "--show-current"]) == "fix-login"

    lines = listed(source)
    assert ("worktree " <> to) in lines
    refute ("worktree " <> from) in lines
    refute Enum.any?(lines, &String.starts_with?(&1, "prunable"))

    # The session's log says where its files went.
    assert [%{"from" => ^from, "to" => ^to, "reason" => "layout"}] =
             events(session, "workspace_moved")

    # The worktree still works as a task branch's.
    assert Workspaces.worktree_branch(Workspaces.get(workspace.id)) == :ok
  end

  test "pending/0 says what would move and changes nothing", %{source: source} do
    {workspace, session} = flat_worktree(source, "fix-login")
    to = target(workspace)

    assert %{moved: [%{id: id, from: from, to: ^to}], skipped: []} = Layout.pending()
    assert id == workspace.id
    assert from == workspace.path

    assert Workspaces.get(workspace.id).path == workspace.path
    assert File.dir?(workspace.path)
    refute File.exists?(to)
    assert events(session, "workspace_moved") == []
    assert Layout.pending() == Layout.pending()
  end

  test "a workspace a session is at work in is skipped, and moved by a later run",
       %{source: source} do
    {workspace, _session} = flat_worktree(source, "busy")
    live = running_session(%{name: "live", workspace_id: workspace.id})

    assert %{moved: [], skipped: [%{id: id, reason: :in_use}]} = Layout.relocate()
    assert id == workspace.id
    assert Workspaces.get(workspace.id).path == workspace.path
    assert File.dir?(workspace.path)

    {:ok, _} = Sessions.set_status(live.id, "completed")

    assert %{moved: [%{id: ^id}], skipped: []} = Layout.relocate()
    assert Workspaces.get(workspace.id).path == target(workspace)
  end

  test "a target that already exists is skipped", %{source: source} do
    {workspace, _session} = flat_worktree(source, "taken")
    File.mkdir_p!(target(workspace))

    assert %{moved: [], skipped: [%{reason: :target_exists}]} = Layout.relocate()
    assert Workspaces.get(workspace.id).path == workspace.path
    assert File.dir?(workspace.path)
  end

  test "a locked worktree is skipped with git's word", %{source: source} do
    {workspace, _session} = flat_worktree(source, "locked")
    git!(source, ["worktree", "lock", workspace.path])

    assert %{moved: [], skipped: [%{reason: {:git, output}}]} = Layout.relocate()
    assert output =~ "locked"
    assert Workspaces.get(workspace.id).path == workspace.path
    assert File.dir?(workspace.path)
  end

  test "a second run moves nothing", %{source: source} do
    {one, _} = flat_worktree(source, "one")
    {two, _} = flat_worktree(source, "two")

    assert %{moved: [_, _]} = Layout.relocate()
    assert Layout.relocate() == %{moved: [], skipped: [], direct: []}
    assert Layout.pending() == %{moved: [], skipped: [], direct: []}
    assert Workspaces.get(one.id).path == target(one)
    assert Workspaces.get(two.id).path == target(two)
  end

  test "a worktree moved on disk whose row was not updated is put right",
       %{source: source} do
    {workspace, _session} = flat_worktree(source, "half-done")
    to = target(workspace)
    File.mkdir_p!(Path.dirname(to))
    # As if the server stopped after the move and before the row's update.
    git!(source, ["worktree", "move", workspace.path, to])

    assert %{moved: [%{id: id, to: ^to, recovered: true}], skipped: []} = Layout.relocate()
    assert id == workspace.id

    moved = Workspaces.get(workspace.id)
    assert %Workspace{path: ^to, removed_at: nil} = moved
    # The check a new task makes no longer finds it missing.
    assert Workspaces.worktree_branch(moved) == :ok
    assert ("worktree " <> to) in listed(source)
  end

  test "a worktree whose directory has gone is left to the workspaces' own checks",
       %{source: source} do
    {workspace, _session} = flat_worktree(source, "gone")
    File.rm_rf!(workspace.path)

    assert %{moved: [], skipped: [%{reason: :missing}]} = Layout.relocate()
    assert %Workspace{removed_at: nil} = Workspaces.get(workspace.id)
  end

  test "worktrees already in worktrees/, and other workspaces, are not touched",
       %{source: source} do
    {:ok, new} = Workspaces.create(%{type: "repo", repo: "app", branch: "new-work"})
    assert Path.dirname(new.path) == Workspaces.worktrees_dir("app")
    {:ok, scratch} = Workspaces.create(%{type: "scratch"})

    assert Layout.relocate() == %{moved: [], skipped: [], direct: []}
    assert Workspaces.get(new.id).path == new.path
    assert Workspaces.get(scratch.id).path == scratch.path
    assert git!(source, ["worktree", "list"]) =~ new.path
  end

  describe "direct-lane rows at Joseph's old clone" do
    defp old_direct(remote) do
      old = Path.join([Paths.get(:workspaces), "app", "direct"])
      File.mkdir_p!(Path.dirname(old))
      git!(Path.dirname(old), ["clone", "--quiet", remote, old])
      identify(old)

      row =
        Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          lane: "direct",
          branch: "main",
          path: old
        })

      {row, old}
    end

    test "are pointed at the listed checkout when the clone is clean and level",
         %{remote: remote, source: source} do
      {row, old} = old_direct(remote)
      session = finished_session(row)

      assert %{direct: [%{from: ^old, to: ^source}], skipped: []} = Layout.pending()
      assert Workspaces.get(row.id).path == old

      assert %{direct: [entry], moved: [], skipped: []} = Layout.relocate()
      assert entry == %{id: row.id, repo: "app", from: old, to: source}
      assert Workspaces.get(row.id).path == source
      # The old clone is left for a person to delete.
      assert File.dir?(Path.join(old, ".git"))
      assert [%{"from" => ^old, "to" => ^source}] = events(session, "workspace_moved")

      # Nothing more to do on a second run.
      assert Layout.relocate() == %{moved: [], skipped: [], direct: []}
    end

    test "stay when the clone holds work that exists nowhere else",
         %{remote: remote} do
      {row, old} = old_direct(remote)
      File.write!(Path.join(old, "README.md"), "changed\n")

      assert %{direct: [], skipped: [%{id: id, reason: reason}]} = Layout.relocate()
      assert id == row.id
      assert {:direct_checkout, ^old, {:uncommitted, ["README.md"]}} = reason
      assert Workspaces.get(row.id).path == old

      git!(old, ["commit", "--quiet", "-am", "second"])

      assert %{skipped: [%{reason: {:direct_checkout, ^old, {:unpushed, 1, "main"}}}]} =
               Layout.relocate()

      assert Workspaces.get(row.id).path == old
    end

    test "stay while a task is at work in the clone", %{remote: remote} do
      {row, old} = old_direct(remote)
      running_session(%{name: "live", workspace_id: row.id})

      assert %{direct: [], skipped: [%{reason: :workspace_in_use}]} = Layout.relocate()
      assert Workspaces.get(row.id).path == old
    end
  end
end
