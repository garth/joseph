defmodule Joseph.Repo.Migrations.NeedsLater do
  use Ecto.Migration

  def change do
    alter table(:needs) do
      # A row with a date in `until` is in Later. It comes back on that
      # date, sooner when the task in `until_task` ends, and for a
      # condition in words (`until_words`) when the user says so.
      add :until, :utc_datetime_usec
      add :until_task, :binary_id
      add :until_words, :string
      # What Joseph does when nobody answers. A question with one is
      # optional: it lapses on the date in `until`.
      add :default, :string
      # When a row came back from Later, which its age is counted from.
      add :back_at, :utc_datetime_usec
    end

    create index(:needs, [:until])
  end
end
