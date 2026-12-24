defmodule Joseph.Repo.Migrations.DevicesPlaceSeq do
  use Ecto.Migration

  # The place in the order of the logins that a device took over from its
  # browser's older record, `nil` for one that took none
  # (`Joseph.Push.subscribe/2`).
  def change do
    alter table(:devices) do
      add :place_seq, :integer
    end
  end
end
