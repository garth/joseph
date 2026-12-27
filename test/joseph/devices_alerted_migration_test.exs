defmodule Joseph.DevicesAlertedMigrationTest do
  # The migrations that number the logins and mark those already told of,
  # run on a database of its own as the release before it left one, or as
  # an earlier build of this change did.
  use ExUnit.Case, async: false

  alias Joseph.Repo

  @before 20_270_110_090_000
  @alerted 20_270_111_090_000
  @place 20_270_114_090_000
  @numbered 20_270_115_090_000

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

  defp at(seconds_ago),
    do: DateTime.utc_now() |> DateTime.add(-seconds_ago, :second) |> DateTime.to_iso8601()

  defp device(id, seconds_ago, opts \\ []) do
    Repo.query!(
      "INSERT INTO devices (id, name, token_hash, method, inserted_at, updated_at, " <>
        "logins_seen_at, last_seen_at) VALUES (?, ?, ?, 'link', ?, ?, ?, ?)",
      [
        id,
        id,
        id,
        at(seconds_ago),
        at(seconds_ago),
        opts[:seen] && at(opts[:seen]),
        opts[:used] && at(opts[:used])
      ]
    )
  end

  defp rows do
    %{rows: rows} =
      Repo.query!(
        "SELECT id, login_seq, logins_seen_seq, alerted_at IS NOT NULL FROM devices ORDER BY login_seq"
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  defp columns do
    %{rows: rows} = Repo.query!("PRAGMA table_info(devices)")
    Enum.map(rows, fn [_cid, name | _] -> name end)
  end

  # Stands for a migration an earlier build ran, as it left the table.
  defp ran(version, sql) do
    Enum.each(sql, &Repo.query!/1)

    Repo.query!("INSERT INTO schema_migrations (version, inserted_at) VALUES (?, ?)", [
      version,
      NaiveDateTime.utc_now() |> NaiveDateTime.to_iso8601()
    ])
  end

  test "numbers the logins in their order, moves the seen marks and marks the old ones as told of",
       %{repo: repo} do
    # Recorded out of order. The last came while the release before was
    # still waiting to tell of it.
    device("c", 5_000)
    device("a", 90_000, seen: 6_000)
    device("b", 7_000)
    device("d", 30)

    assert migrate(repo, :up, all: true) == [
             @alerted,
             20_270_112_090_000,
             20_270_113_090_000,
             @place,
             @numbered,
             20_270_117_090_000,
             20_270_118_090_000,
             20_270_120_090_000,
             20_270_121_090_000
           ]

    assert rows() == [{"a", 1, 2, 1}, {"b", 2, nil, 1}, {"c", 3, nil, 1}, {"d", 4, nil, 0}]

    assert migrate(repo, :down, to: @alerted) == [
             20_270_121_090_000,
             20_270_120_090_000,
             20_270_118_090_000,
             20_270_117_090_000,
             @numbered,
             @place,
             20_270_113_090_000,
             20_270_112_090_000,
             @alerted
           ]

    refute "login_seq" in columns()
    refute "alerted_at" in columns()
    # The release before finds the mark it kept.
    assert "logins_seen_at" in columns()
  end

  test "leaves the logins of the release before's last hour to be told of, however long it was stopped",
       %{repo: repo} do
    # The release before stopped two hours ago, a minute after the last
    # login, and the update comes now.
    device("old", 90_000, used: 7_150)
    device("last", 7_200)

    migrate(repo, :up, all: true)

    assert rows() == [{"old", 1, nil, 1}, {"last", 2, nil, 0}]
  end

  test "counts the events the release before wrote as a sign that it ran", %{repo: repo} do
    device("told", 10_800)
    device("late", 9_000)

    Repo.query!(
      "INSERT INTO sessions (id, kind, status, origin, priority, created_at, updated_at) " <>
        "VALUES ('s', 'coordinator', 'idle', 'user', 0, ?, ?)",
      [at(20_000), at(20_000)]
    )

    Repo.query!(
      "INSERT INTO events (session_id, seq, type, sender, payload, inserted_at) " <>
        "VALUES ('s', 1, 'progress', 'user', '{}', ?)",
      [at(6_000)]
    )

    migrate(repo, :up, all: true)

    # Ran for an hour after the first, not after the second.
    assert rows() == [{"told", 1, nil, 1}, {"late", 2, nil, 0}]
  end

  # The tables as the earlier builds of this change left them, each with
  # its version of `20270111090000` already run, which is not run again.
  @alerted_only [
    "ALTER TABLE devices ADD COLUMN alerted_at TEXT",
    "UPDATE devices SET alerted_at = inserted_at"
  ]
  @numbered_in_place @alerted_only ++
                       [
                         "ALTER TABLE devices ADD COLUMN login_seq INTEGER",
                         "ALTER TABLE devices ADD COLUMN logins_seen_seq INTEGER",
                         "ALTER TABLE devices ADD COLUMN login_zone TEXT",
                         "UPDATE devices SET login_seq = (SELECT count(*) FROM devices AS d " <>
                           "WHERE d.inserted_at < devices.inserted_at " <>
                           "OR (d.inserted_at = devices.inserted_at AND d.id <= devices.id))",
                         "UPDATE devices SET logins_seen_seq = 7 WHERE logins_seen_at IS NOT NULL",
                         "CREATE UNIQUE INDEX devices_login_seq_index ON devices (login_seq)"
                       ]
  @with_revoked_by @numbered_in_place ++ ["ALTER TABLE devices ADD COLUMN revoked_by TEXT"]

  for {name, sql, place?} <- [
        {"alerted_at alone", @alerted_only, false},
        {"the numbers", @numbered_in_place, false},
        {"revoked_by", @with_revoked_by, false},
        {"place_seq", @with_revoked_by, true}
      ] do
    test "an earlier build's database that had #{name} gets every column", %{repo: repo} do
      device("a", 90_000, seen: 6_000)
      device("b", 7_000)
      ran(@alerted, unquote(sql))

      if unquote(place?),
        do: ran(@place, ["ALTER TABLE devices ADD COLUMN place_seq INTEGER"])

      # Told of by that build, or still waiting for it.
      Repo.query!("UPDATE devices SET alerted_at = NULL WHERE id = 'b'")

      migrate(repo, :up, all: true)

      fields = Enum.map(Joseph.Auth.Device.__schema__(:fields), &to_string/1)
      assert fields -- columns() == []
      assert [_, _] = Repo.all(Joseph.Auth.Device)

      # Numbered once, by whichever migration added the column: a mark
      # the build kept stays as it was.
      seen = if unquote(sql) == @alerted_only, do: 2, else: 7
      assert rows() == [{"a", 1, seen, 1}, {"b", 2, nil, 0}]

      %{rows: [[1]]} =
        Repo.query!(
          "SELECT count(*) FROM pragma_index_list('devices') WHERE name = 'devices_login_seq_index'"
        )
    end
  end
end
