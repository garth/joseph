defmodule Joseph.Repo.Migrations.SessionsSandbox do
  use Ecto.Migration

  def change do
    # Whether the session's agent runs in the sandbox (Joseph.Sandbox). It
    # is set before the agent's first start and kept, so that the agent is
    # resumed the way it was started whatever the policy says by then.
    alter table(:sessions) do
      add :sandbox, :boolean, null: false, default: false
    end
  end
end
