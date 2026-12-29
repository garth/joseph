defmodule Joseph.Workspaces.Workspace do
  @moduledoc """
  A place on disk where sessions work.

  `removed_at` is set once the server has deleted the directory. The row
  stays, so a session's history still says where it worked.
  """

  use Ecto.Schema

  @types ~w(repo scratch named none)

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "workspaces" do
    field :type, :string
    field :path, :string
    field :repo, :string
    field :branch, :string
    field :lane, :string
    # Whether a task branch's workspace is a repository of the task's own
    # (`Joseph.Workspaces.Copy`) and not a worktree of the listed checkout.
    field :copy, :boolean, default: false
    field :vault_path, :string
    field :ttl, :integer
    field :promoted_at, :utc_datetime_usec
    field :removed_at, :utc_datetime_usec
    # Set on a new worktree whose branch was cut from what was last
    # fetched: why the server would not fetch, or why its fetch failed.
    field :fetch_refused, :string, virtual: true
    field :fetch_failed, :string, virtual: true

    timestamps(type: :utc_datetime_usec)
  end

  def types, do: @types
end
