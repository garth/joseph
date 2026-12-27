defmodule Joseph.Repo.Migrations.AppKeysUnlock do
  use Ecto.Migration

  def change do
    # The public half of a second key the app holds, which Android lets it
    # sign with only while the phone is unlocked (Joseph.Phone.Unlock), and
    # whether the phone has a screen lock that asks for a PIN, a pattern or
    # a password, as the app last said. Both are empty until an app that
    # knows of them has connected.
    alter table(:app_keys) do
      add :unlock_key, :string
      add :lock_secure, :boolean
    end
  end
end
