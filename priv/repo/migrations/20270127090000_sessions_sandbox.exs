defmodule Joseph.Repo.Migrations.SessionsSandbox do
  use Ecto.Migration

  def change do
    # Whether the session's agent runs in the sandbox (Joseph.Sandbox). It
    # is set before the agent's first start and kept, so that the agent is
    # resumed the way it was started whatever the policy says by then.
    # sandbox_rule is the setting that decided, in or out, for the mark on
    # the task's card. It is empty on a server with no sandbox.
    alter table(:sessions) do
      add :sandbox, :boolean, null: false, default: false
      add :sandbox_rule, :string
    end
  end
end
