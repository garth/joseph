defmodule Joseph.Repo.Migrations.AddAttentionToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      # Why a session that is not closed needs someone to look at it:
      # `stopped_without_report` or `stalled`.
      add :attention, :string
    end
  end
end
