defmodule Joseph.Repo.Migrations.CreateUsage do
  use Ecto.Migration

  def change do
    # The latest answer of each source of each harness: when it was taken,
    # which account and plan it was about, whether the plan allows
    # ordinary use, and the kind of the last error when the last reading
    # failed.
    create table(:usage_sources, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      add :source, :string, null: false
      # When the source took its latest answer; nil until it has given one.
      add :observed_at, :utc_datetime_usec
      add :account, :string
      # When an answer named another account than the source's answer
      # before it.
      add :account_changed_at, :utc_datetime_usec
      add :plan, :string
      # Codex's ordinaryUsageAllowed: false when the account may not use
      # its included allowance, nil when the source does not say.
      add :allowed, :boolean
      add :error, :string
      add :error_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:usage_sources, [:harness, :source])

    # The windows of each source's latest answer, which replace the ones
    # of its answer before.
    create table(:usage_windows, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      add :source, :string, null: false
      # Names the window within its harness, such as five_hour or
      # seven_day:fable.
      add :key, :string, null: false
      add :label, :string, null: false
      # The model a limit is for, when it is not for the whole plan.
      add :model, :string
      add :window_minutes, :integer
      add :used_percent, :float, null: false
      add :resets_at, :utc_datetime
      # When the source took the figure, which can be long before the
      # server read it.
      add :observed_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:usage_windows, [:harness, :source, :key])

    # Turns that failed because a limit was reached.
    create table(:usage_limit_hits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      add :model, :string
      # Not a reference: the record outlives nothing, but needs no join.
      add :session_id, :binary_id
      add :session_name, :string
      add :error, :string
      add :message, :text
      # What the message says: the harness's name for the limit, such as
      # Fable or session, and when it resets.
      add :limit, :string
      add :resets_at, :utc_datetime
      # The window the message names, when it names one, which counts as
      # used up until it resets.
      add :key, :string
      add :label, :string
      add :window_model, :string
      add :window_minutes, :integer
      # The account the harness was on when the limit was hit, as its
      # sources last said.
      add :account, :string

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:usage_limit_hits, [:inserted_at])
  end
end
