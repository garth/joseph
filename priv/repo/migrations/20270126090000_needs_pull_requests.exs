defmodule Joseph.Repo.Migrations.NeedsPullRequests do
  use Ecto.Migration

  def up do
    alter table(:needs) do
      # For a row of kind `pull_request`, what GitHub last said of the
      # pull request: `draft`, `pending`, `failed`, `passed` or `open`.
      add :state, :string
      # The task whose pull request a row in Later waits for.
      add :until_pr, :binary_id
    end

    flush()

    # A row for the pull request of each task that is not archived, with
    # the address as far as its number. A task that is still going has
    # one too: it records no event when it ends with the address it has,
    # and the list waits for its end. The first look at GitHub settles
    # those merged or closed since, and until it has answered none of them
    # is listed.
    %{rows: tasks} =
      repo().query!("""
      SELECT id, pr_url, updated_at FROM sessions
      WHERE kind != 'coordinator' AND status != 'archived'
        AND pr_url LIKE 'https://github.com/%/pull/%'
      """)

    part = "[A-Za-z0-9_][A-Za-z0-9._-]*"
    address = ~r{\Ahttps://github\.com/#{part}/#{part}/pull/\d+(?=[/?#]|\z)}

    for [id, pr_url, at] <- tasks, [url] <- [Regex.run(address, pr_url)] do
      repo().query!(
        """
        INSERT INTO needs (id, kind, session_id, seq, title, waits, inserted_at)
        VALUES (?1, 'pull_request', ?2, 0, ?3, 0, ?4)
        """,
        [Ecto.UUID.generate(), id, url, at]
      )
    end
  end

  def down do
    execute("DELETE FROM needs WHERE kind = 'pull_request'")

    alter table(:needs) do
      remove :state
      remove :until_pr
    end
  end
end
