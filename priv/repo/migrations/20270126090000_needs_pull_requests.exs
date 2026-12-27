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

    # A row for the pull request of each finished task that is not
    # archived. The first look at GitHub settles those merged or closed
    # since, and until it has answered none of them is listed.
    execute("""
    INSERT INTO needs (id, kind, session_id, seq, title, waits, inserted_at)
    SELECT lower(
             hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
             substr(hex(randomblob(2)), 2) || '-a' || substr(hex(randomblob(2)), 2) ||
             '-' || hex(randomblob(6))
           ),
           'pull_request', id, 0, pr_url, 0, updated_at
    FROM sessions
    WHERE kind != 'coordinator'
      AND status IN ('completed', 'failed', 'cancelled')
      AND pr_url LIKE 'https://github.com/%/pull/%'
    """)
  end

  def down do
    execute("DELETE FROM needs WHERE kind = 'pull_request'")

    alter table(:needs) do
      remove :state
      remove :until_pr
    end
  end
end
