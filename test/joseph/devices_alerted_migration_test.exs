defmodule Joseph.DevicesAlertedMigrationTest do
  # The migration that numbers the logins and marks those already told of,
  # run on a database of its own as the release before it left one.
  use ExUnit.Case, async: false

  alias Joseph.Repo

  @before 20_270_110_090_000
  @migration 20_270_111_090_000

  # The module of a migration that `mix test` has just run is defined again.
  setup do
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)
  end

  setup do
    path = Path.join(System.tmp_dir!(), "devices-#{System.unique_integer([:positive])}.db")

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

  defp device(id, seconds_ago, seen_ago \\ nil) do
    at = &(DateTime.utc_now() |> DateTime.add(-&1, :second) |> DateTime.to_iso8601())

    Repo.query!(
      "INSERT INTO devices (id, name, token_hash, method, inserted_at, updated_at, logins_seen_at) " <>
        "VALUES (?, ?, ?, 'link', ?, ?, ?)",
      [id, id, id, at.(seconds_ago), at.(seconds_ago), seen_ago && at.(seen_ago)]
    )
  end

  defp rows do
    %{rows: rows} =
      Repo.query!(
        "SELECT id, login_seq, logins_seen_seq, alerted_at IS NOT NULL FROM devices ORDER BY login_seq"
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  test "numbers the logins in their order, moves the seen marks and marks the old ones as told of",
       %{repo: repo} do
    # Recorded out of order. The last came while the release before was
    # still waiting to tell of it.
    device("c", 5_000)
    device("a", 90_000, 6_000)
    device("b", 7_000)
    device("d", 30)

    assert migrate(repo, :up, to: @migration) == [@migration]
    assert rows() == [{"a", 1, 2, 1}, {"b", 2, nil, 1}, {"c", 3, nil, 1}, {"d", 4, nil, 0}]

    assert migrate(repo, :down, to: @migration) == [@migration]
    %{columns: columns} = Repo.query!("SELECT * FROM devices")
    refute "login_seq" in columns
    # The release before finds the mark it kept.
    assert "logins_seen_at" in columns
  end
end
