defmodule Joseph.Repo.Migrations.AppKeysLocation do
  use Ecto.Migration

  def change do
    # Whether the user has let Joseph ask this phone where it is, as the
    # app last said (Joseph.Phone.Location). The switch itself is on the
    # phone. No location is ever stored.
    alter table(:app_keys) do
      add :location, :boolean, null: false, default: false
    end
  end
end
