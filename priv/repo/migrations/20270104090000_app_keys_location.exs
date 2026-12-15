defmodule Joseph.Repo.Migrations.AppKeysLocation do
  use Ecto.Migration

  def change do
    # Whether the user has let Joseph ask this phone where it is, as the
    # app last said (Joseph.Phone.Location). The switch itself is on the
    # phone. No location is ever stored. The times the phone was asked in
    # the last hour are, as a list of milliseconds, to hold the asking to
    # its limits.
    alter table(:app_keys) do
      add :location, :boolean, null: false, default: false
      add :location_asked, {:array, :integer}, null: false, default: []
    end
  end
end
