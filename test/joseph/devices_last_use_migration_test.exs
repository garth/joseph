defmodule Joseph.DevicesLastUseMigrationTest do
  # The migration that works out when each device was last used, run on a
  # database of its own as the release before it left one.
  use ExUnit.Case, async: false

  import Joseph.DeviceHelpers, only: [last_used: 1]

  alias Joseph.Auth
  alias Joseph.Auth.Device
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @last_use 20_270_127_090_000
  @day 24 * 60 * 60

  setup do
    # The module of a migration that `mix test` has just run is defined again.
    Code.put_compiler_option(:ignore_module_conflict, true)
    path = Path.join(System.tmp_dir!(), "last-use-#{System.unique_integer([:positive])}.db")

    {:ok, repo} =
      Repo.start_link(
        name: nil,
        database: path,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    before = Repo.put_dynamic_repo(repo)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, false)
      Repo.put_dynamic_repo(before)
      for end_ <- ["", "-wal", "-shm"], do: File.rm(path <> end_)
    end)

    migrate(repo, to_exclusive: @last_use)
    {:ok, repo: repo}
  end

  defp migrate(repo, opts) do
    path = Ecto.Migrator.migrations_path(Repo)
    Ecto.Migrator.run(Repo, path, :up, opts ++ [dynamic_repo: repo, log: false])
  end

  defp ago(days), do: DateTime.add(DateTime.utc_now(), -days * @day)

  defp device(name, fields) do
    Repo.insert!(
      struct!(%Device{name: name, token_hash: name, method: "link", inserted_at: ago(90)}, fields)
    )
  end

  test "takes the newest sign of use there is, and leaves a revoked device as it was", %{
    repo: repo
  } do
    [seen, app, zone, never, revoked] = [
      device("seen", last_seen_at: ago(3)),
      device("app", last_seen_at: ago(40)),
      device("zone", last_seen_at: ago(50), time_zone_at: ago(6)),
      device("never", inserted_at: ago(20)),
      device("revoked", last_seen_at: ago(40), time_zone_at: ago(1), revoked_at: ago(1))
    ]

    unused = device("unused", last_seen_at: ago(31), time_zone_at: ago(60))

    # Its app has held a connection for weeks, with no request.
    key =
      Repo.insert!(%Key{
        device_id: app.id,
        public_key: "key",
        connected_at: ago(9),
        disconnected_at: ago(12)
      })

    assert migrate(repo, all: true) |> hd() == @last_use

    assert last_used(seen) == seen.last_seen_at
    assert last_used(app) == key.connected_at
    assert last_used(zone) == zone.time_zone_at
    assert last_used(never) == never.inserted_at
    assert last_used(unused) == unused.last_seen_at
    assert last_used(revoked) == revoked.last_seen_at

    # Only the one with no sign of use in 30 days is logged out.
    assert Enum.map(Auth.list_devices(), & &1.name) |> Enum.sort() == ~w(app never seen zone)
  end
end
