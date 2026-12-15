defmodule Joseph.Repo.Migrations.AppKeysAdb do
  use Ecto.Migration

  def change do
    # Where the phone says adb can be reached on it, and when it said so
    # (Joseph.Phone.Adb). No port means the phone found none.
    alter table(:app_keys) do
      add :adb_address, :string
      add :adb_port, :integer
      add :adb_kind, :string
      # The tailnet node the address is, by the server's own finding.
      add :adb_node, :string
      add :adb_at, :utc_datetime_usec
    end
  end
end
