defmodule Joseph.NeedsDecisionsMigrationTest do
  # The migration that adds the table of decisions and lets one question
  # wait for a task, run on a database of its own as the release before it
  # left one.
  use ExUnit.Case, async: false

  alias Joseph.Repo

  @before 20_270_126_100_000
  @decisions 20_270_129_090_000
  @joseph "00000000-0000-4000-8000-000000000001"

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

  defp session(id, kind, status) do
    Repo.query!(
      "INSERT INTO sessions (id, kind, status, origin, priority, created_at, updated_at) " <>
        "VALUES (?, ?, ?, 'user', 0, '2027-01-02T09:00:00.000000Z', '2027-01-02T09:00:00.000000Z')",
      [id, kind, status]
    )
  end

  # A question of Joseph's about `tasks`, as message `seq`.
  defp question(seq, tasks, waits) do
    at = "2027-01-03T09:0#{seq}:00.000000Z"

    Repo.query!(
      "INSERT INTO events (session_id, seq, type, sender, payload, inserted_at) " <>
        "VALUES (?, ?, 'user_notified', 'joseph', ?, ?)",
      [@joseph, seq, Jason.encode!(%{message: "Question #{seq}", tasks: tasks}), at]
    )

    Repo.query!(
      "INSERT INTO needs (id, session_id, seq, kind, title, task_id, waits, inserted_at) " <>
        "VALUES (?, ?, ?, 'question', ?, ?, ?, ?)",
      ["need-#{seq}", @joseph, seq, "Question #{seq}", hd(tasks), waits, at]
    )
  end

  test "keeps the last question that waits for a task, and can be undone", %{repo: repo} do
    session(@joseph, "coordinator", "idle")
    for id <- ["a", "b", "c"], do: session(id, "worker", "waiting_input")
    session("d", "worker", "running")

    # About two tasks, and then about one of them.
    question(1, ["a", "b"], 1)
    question(2, ["a"], 1)
    # Alone with its task.
    question(3, ["c"], 1)
    # Of one task too, but no task waits for them.
    question(4, ["d"], 0)
    question(5, ["d"], 0)

    assert migrate(repo, :up, to: @decisions) |> List.last() == @decisions

    assert Repo.query!("SELECT seq, settled_how FROM needs ORDER BY seq").rows == [
             [1, "replaced"],
             [2, nil],
             [3, nil],
             [4, nil],
             [5, nil]
           ]

    # The schemas read what is there.
    assert [%{settled_at: %DateTime{}, head: nil} | _] =
             Repo.all(Joseph.Needs.Need) |> Enum.sort_by(& &1.seq)

    assert Repo.all(Joseph.Needs.Decision) == []

    assert migrate(repo, :down, to: @decisions) == [@decisions]
    %{rows: rows} = Repo.query!("PRAGMA table_info(needs)")
    refute Enum.any?(rows, fn [_cid, name | _] -> name == "head" end)
    assert Repo.query!("SELECT count(*) FROM needs").rows == [[5]]
  end
end
