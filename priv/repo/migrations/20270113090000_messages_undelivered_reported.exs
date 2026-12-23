defmodule Joseph.Repo.Migrations.MessagesUndeliveredReported do
  use Ecto.Migration

  def change do
    # When the sender of a message that was never delivered, because its
    # receiver closed first, was told so. Until then the watch tells it.
    alter table(:messages) do
      add :undelivered_reported_at, :utc_datetime_usec
    end

    # The limits and the waits for replies count a link's messages.
    create index(:messages, [:link_id, :id])
  end
end
