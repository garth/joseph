defmodule Joseph.NeedsDecisionsMigrationTest do
  # The migration that adds the table of decisions, run on a database of its
  # own as the release before it left one.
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
      ["need-#{seq}", @joseph, seq, "Question #{seq}", List.first(tasks), waits, at]
    )
  end

  # The user's answer to message `seq`, as an input in `state`.
  defp answer(seq, input, state) do
    at = "2027-01-03T10:0#{seq}:00.000000Z"
    payload = %{input_seq: input, body: "Yes", reply_to: %{message: seq}}

    Repo.query!(
      "INSERT INTO events (session_id, seq, type, sender, payload, inserted_at) " <>
        "VALUES (?, ?, 'input_queued', 'user', ?, ?)",
      [@joseph, 100 + seq, Jason.encode!(payload), at]
    )

    Repo.query!(
      "INSERT INTO inputs (session_id, seq, sender, body, state, idempotency_key, " <>
        "inserted_at, updated_at) VALUES (?, ?, 'user', 'Yes', ?, ?, ?, ?)",
      [@joseph, input, state, "key-#{input}", at, at]
    )

    Repo.query!("UPDATE needs SET settled_at = ?, settled_how = 'replied' WHERE seq = ?", [
      at,
      seq
    ])
  end

  test "closes no question, whatever tasks it mentions, and can be undone", %{repo: repo} do
    session(@joseph, "coordinator", "idle")
    for id <- ["a", "b"], do: session(id, "worker", "waiting_input")

    # About two tasks, and then about one of them. Nobody can tell whether
    # the second asks what the first did.
    question(1, ["a", "b"], 1)
    question(2, ["a"], 1)

    assert migrate(repo, :up, to: @decisions) |> List.last() == @decisions

    # The schemas read what is there.
    assert [%{settled_at: nil, head: nil}, %{settled_at: nil}] =
             Repo.all(Joseph.Needs.Need) |> Enum.sort_by(& &1.seq)

    assert Repo.all(Joseph.Needs.Decision) == []

    assert migrate(repo, :down, to: @decisions) == [@decisions]
    %{rows: rows} = Repo.query!("PRAGMA table_info(needs)")
    refute Enum.any?(rows, fn [_cid, name | _] -> name == "head" end)
    assert Repo.query!("SELECT count(*) FROM needs WHERE settled_at IS NULL").rows == [[2]]
  end

  test "an answer that is on its way at the update keeps its question", %{repo: repo} do
    session(@joseph, "coordinator", "running")
    for seq <- 1..3, do: question(seq, [], 0)
    answer(1, 11, "queued")
    answer(2, 12, "delivered")

    migrate(repo, :up, to: @decisions)

    assert [decision] = Repo.all(Joseph.Needs.Decision)
    assert {:ok, _} = Ecto.UUID.cast(decision.id)

    assert %{action: "answer", attempt: 0, session_id: @joseph, input_seq: 11} = decision
    assert {decision.subject, decision.version} == {"question:" <> @joseph, "1"}
    assert decision.delivered_at == nil and decision.lost_at == nil
    assert Joseph.Needs.Decision.answered(DateTime.utc_now()) == [{@joseph, 1}]
  end
end
