defmodule Joseph.Repo.Migrations.DevicesNewLoginNotices do
  use Ecto.Migration

  def up do
    # The newest login of another device that this one has been shown
    # (JosephWeb.Auth), so that a page opened later shows those it missed.
    alter table(:devices) do
      add :logins_seen_at, :utc_datetime_usec
    end

    flush()

    # Until now a login with the code was recorded as `link`, and nothing
    # says which of the two a device used. Say so, rather than guess.
    execute("UPDATE devices SET method = 'link_or_code' WHERE method = 'link'")
  end

  def down do
    execute("UPDATE devices SET method = 'link' WHERE method IN ('link_or_code', 'code')")

    alter table(:devices) do
      remove :logins_seen_at
    end
  end
end
