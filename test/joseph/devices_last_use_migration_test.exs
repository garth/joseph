defmodule Joseph.DevicesLastUseMigrationTest do
  # The migration that starts every device's 30 days at the update, run on a
  # database of its own as the release before it left one.
  use ExUnit.Case, async: false

  import Joseph.DeviceHelpers, only: [last_used: 1]

  alias Joseph.Auth
  alias Joseph.Auth.Device
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @last_use 20_270_126_100_000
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

  # Only the fields named, since the schema has one the table does not yet.
  defp device(name, fields) do
    row = %{id: Ecto.UUID.generate(), name: name, token_hash: name, method: "link"}
    row = Map.merge(row, %{inserted_at: ago(90), updated_at: ago(90)})
    {1, _} = Repo.insert_all(Device, [Enum.into(fields, row)])
    struct!(Device, Enum.into(fields, row))
  end

  test "gives every device that is logged in 30 days from the update, whatever was recorded", %{
    repo: repo
  } do
    # A tab that has been open for weeks looks as one closed then does.
    device("tab", last_seen_at: ago(31), time_zone_at: ago(31))
    device("never", [])
    device("recent", last_seen_at: ago(3))
    revoked = device("revoked", last_seen_at: ago(40), revoked_at: ago(1))

    phone = device("phone", last_seen_at: ago(40))
    Repo.insert!(%Key{device_id: phone.id, public_key: "key", connected_at: ago(40)})

    assert migrate(repo, all: true) |> hd() == @last_use

    assert Enum.map(Auth.list_devices(), & &1.name) |> Enum.sort() == ~w(never phone recent tab)

    for device <- Auth.list_devices() do
      assert DateTime.diff(DateTime.utc_now(), device.last_seen_at) in 0..60
      refute device.editor_restart_owed
    end

    assert last_used(revoked) == revoked.last_seen_at

    # The text is what the adapter writes, or the two would not compare.
    %{rows: rows} =
      Repo.query!("SELECT last_seen_at FROM devices WHERE revoked_at IS NULL")

    for [text] <- rows do
      {:ok, at, 0} = DateTime.from_iso8601(text)
      assert {:ok, ^text} = Ecto.Type.adapter_dump(Repo.__adapter__(), :utc_datetime_usec, at)
    end
  end
end
