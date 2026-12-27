defmodule Joseph.Repo.Migrations.WorkspacesCopy do
  use Ecto.Migration

  def change do
    # Whether a task branch's workspace is a repository of the task's own
    # (Joseph.Workspaces.Copy), as a sandboxed task gets, and not a
    # worktree of the listed checkout.
    alter table(:workspaces) do
      add :copy, :boolean, null: false, default: false
    end
  end
end
