defmodule Joseph.Workspaces.OverviewTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Overview, Workspace}

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-overview-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    Application.put_env(:joseph, :repos, %{
      "app" => Path.join(root, "app"),
      "site" => %{path: Path.join(root, "site"), mode: "direct"},
      "tools" => %{path: Path.join(root, "tools"), mode: "mixed"}
    })

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp insert!(fields), do: Repo.insert!(struct(Workspace, fields))

  defp by_id(entries), do: Map.new(entries, &{&1.id, &1})

  test "lists the configured repositories with their git mode and default lane" do
    entries = by_id(Overview.list())

    assert %{kind: :repo, name: "app", mode: "mixed", default_lane: "branch"} =
             entries["repo-app"]

    assert %{kind: :repo, mode: "direct", default_lane: "direct"} = entries["repo-site"]
    assert %{kind: :repo, mode: "mixed", default_lane: "branch"} = entries["repo-tools"]
    assert entries["repo-app"].path =~ "/app"
  end

  test "lists every workspace row not yet removed, with its task", %{root: root} do
    # The direct-lane row here is one from before the direct lane worked in
    # the listed checkout, at a clone of its own, which is listed apart.
    worktree =
      insert!(
        type: "repo",
        repo: "app",
        lane: "branch",
        branch: "fix-login",
        path: Path.join(root, "wt")
      )

    clone =
      insert!(
        type: "repo",
        repo: "site",
        lane: "direct",
        branch: "main",
        path: Path.join(root, "d")
      )

    named =
      insert!(
        type: "named",
        vault_path: "workspaces/research/espresso",
        path: Path.join(root, "named")
      )

    scratch = insert!(type: "scratch", path: Path.join(root, "scratch"))
    removed = insert!(type: "scratch", path: "/nowhere", removed_at: DateTime.utc_now())

    task = create_session(%{name: "Fix the login", workspace_id: worktree.id})
    create_session(%{name: "First", workspace_id: clone.id})
    later = create_session(%{name: "Second", workspace_id: clone.id})
    create_session(%{name: "Scratch work", workspace_id: scratch.id})

    entries = by_id(Overview.list())
    refute Map.has_key?(entries, "ws-" <> removed.id)

    assert %{
             kind: :worktree,
             name: "fix-login",
             repo: "app",
             lane: "branch",
             branch: "fix-login",
             mode: "mixed",
             default_lane: "branch",
             tasks: 1
           } = entries["ws-" <> worktree.id]

    assert entries["ws-" <> worktree.id].task.id == task.id

    assert %{kind: :clone, name: "site", lane: "direct", branch: "main", mode: "direct", tasks: 2} =
             entries["ws-" <> clone.id]

    assert entries["ws-" <> clone.id].task.id == later.id

    assert %{kind: :named, name: "research/espresso", task: nil} = entries["ws-" <> named.id]
    assert %{kind: :scratch, name: "Scratch work"} = entries["ws-" <> scratch.id]
  end

  test "the direct lane is the repository's own entry, listed and measured once",
       %{root: root} do
    site = Path.join(root, "site")

    direct =
      insert!(type: "repo", repo: "site", lane: "direct", branch: "main", path: site)

    create_session(%{name: "First", workspace_id: direct.id})
    later = create_session(%{name: "Second", workspace_id: direct.id})

    entries = Overview.list()
    refute Enum.any?(entries, &(&1.id == "ws-" <> direct.id))
    assert [_one] = Enum.filter(entries, &(&1.path == site))

    paths = Enum.map(entries, & &1.path)
    assert paths == Enum.uniq(paths)

    assert %{kind: :repo, lane: "direct", branch: "main", mode: "direct", tasks: 2} =
             entry = by_id(entries)["repo-site"]

    assert entry.task.id == later.id

    # A repository whose direct lane has not been used has none of that.
    assert %{lane: nil, branch: nil, task: nil, tasks: 0} = by_id(entries)["repo-app"]
  end

  test "a none workspace is listed by its task's private folder while that is there" do
    shown = insert!(type: "none")
    hidden = insert!(type: "none")
    task = create_session(%{name: "Tools only", workspace_id: shown.id})
    create_session(%{name: "Long gone", workspace_id: hidden.id})

    dir = Workspaces.private_dir(task.id)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    entries = by_id(Overview.list())
    assert %{kind: :none, name: "Tools only", path: ^dir} = entries["ws-" <> shown.id]
    refute Map.has_key?(entries, "ws-" <> hidden.id)
    assert Path.dirname(dir) == Paths.get(:scratch)
  end

  test "sorts by type and name, or by size with the unmeasured last", %{root: root} do
    a = insert!(type: "scratch", path: Path.join(root, "a"))
    b = insert!(type: "named", vault_path: "workspaces/zebra", path: Path.join(root, "b"))
    c = insert!(type: "named", vault_path: "workspaces/apple", path: Path.join(root, "c"))

    kinds = Overview.list() |> Enum.map(& &1.kind) |> Enum.dedup()
    assert kinds == [:repo, :named, :scratch]

    names = Overview.list() |> Enum.filter(&(&1.kind == :named)) |> Enum.map(& &1.name)
    assert names == ["apple", "zebra"]

    sizes = %{a.path => %{bytes: 10}, b.path => %{bytes: 5_000}, c.path => %{bytes: nil}}
    sorted = Overview.sort(Overview.list(), :size, sizes) |> Enum.map(& &1.path)
    assert Enum.take(sorted, 2) == [b.path, a.path]
    assert c.path in Enum.drop(sorted, 2)
  end
end
