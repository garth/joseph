defmodule Joseph.NeedsPullRequestsMigrationTest do
  # The migration that gives the pull requests of the tasks there are a
  # row in the Needs you list, run on a database of its own as the release
  # before it left one.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Joseph.Repo

  @before 20_270_125_090_000
  @pull_requests 20_270_126_090_000
  @pr "https://github.com/example/songs/pull/12"

  # The module of a migration that `mix test` has just run is defined again.
  setup do
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)
  end

  setup do
    path = Path.join(System.tmp_dir!(), "needs-#{System.unique_integer([:positive])}.db")

    {:ok, repo} =
      Repo.start_link(
        name: nil,
        database: path,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    before = Repo.put_dynamic_repo(repo)

    on_exit(fn -> for end_ <- ["", "-wal", "-shm"], do: File.rm(path <> end_) end)
    migrate(repo, :up, to: @before)

    on_exit(fn -> Repo.put_dynamic_repo(before) end)
    {:ok, repo: repo}
  end

  defp migrate(repo, direction, opts),
    do:
      Ecto.Migrator.run(
        Repo,
        Ecto.Migrator.migrations_path(Repo),
        direction,
        opts ++ [dynamic_repo: repo, log: false]
      )

  defp session(id, kind, status, pr_url) do
    Repo.query!(
      "INSERT INTO sessions (id, kind, status, origin, priority, pr_url, created_at, updated_at) " <>
        "VALUES (?, ?, ?, 'user', 0, ?, '2027-01-02T09:00:00.000000Z', ?)",
      [id, kind, status, pr_url, "2027-01-0#{String.length(id)}T09:00:00.000000Z"]
    )
  end

  defp columns do
    %{rows: rows} = Repo.query!("PRAGMA table_info(needs)")
    Enum.map(rows, fn [_cid, name | _] -> name end)
  end

  test "gives each task that is not archived a row for its pull request on github.com",
       %{repo: repo} do
    session("done", "worker", "completed", @pr <> "/files")
    session("broke", "worker", "failed", "https://github.com/example/songs/pull/13?diff=split")
    session("stopped", "worker", "cancelled", "https://github.com/example/songs/pull/14")
    # Review of PR #276, defect 3: a task that has not ended records no
    # event when it ends with the address it has.
    session("working", "worker", "running", @pr)
    session("asking", "worker", "waiting_input", "https://github.com/example/songs/pull/15")

    session("old", "worker", "archived", "https://github.com/example/songs/pull/16")
    session("joseph", "coordinator", "idle", "https://github.com/example/songs/pull/17")
    session("away", "worker", "completed", "https://git.example.com/example/songs/pull/3")
    session("none", "worker", "completed", nil)
    session("issue", "worker", "completed", "https://github.com/example/songs/issues/18")
    session("bare", "worker", "completed", "https://github.com/example/songs/pull/")
    session("more", "worker", "completed", "https://github.com/example/songs/pull/19x")

    assert migrate(repo, :up, to: @pull_requests) == [@pull_requests]

    %{rows: rows} =
      Repo.query!(
        "SELECT session_id, title, kind, seq, waits, state, settled_at, inserted_at " <>
          "FROM needs ORDER BY title, session_id"
      )

    assert Enum.map(rows, &Enum.take(&1, 2)) == [
             ["done", @pr],
             ["working", @pr],
             ["broke", "https://github.com/example/songs/pull/13"],
             ["stopped", "https://github.com/example/songs/pull/14"],
             ["asking", "https://github.com/example/songs/pull/15"]
           ]

    assert Enum.all?(rows, &match?([_, _, "pull_request", 0, 0, nil, nil, _], &1))
    # Since the task last changed.
    assert ["done", _, _, _, _, _, _, "2027-01-04T09:00:00.000000Z"] = hd(rows)
    # The schema reads them. It has columns that came later.
    then_there = [:id, :session_id, :title, :state, :settled_at, :inserted_at]
    assert length(Repo.all(from n in Joseph.Needs.Need, select: ^then_there)) == 5

    assert migrate(repo, :down, to: @pull_requests) == [@pull_requests]
    assert Repo.query!("SELECT count(*) FROM needs").rows == [[0]]
    refute "state" in columns()
    refute "until_pr" in columns()
  end
end
