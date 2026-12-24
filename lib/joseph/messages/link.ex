defmodule Joseph.Messages.Link do
  @moduledoc """
  A link Joseph granted between two tasks (`Joseph.Messages`). `a_id`
  sorts before `b_id`. Each task's workspace type, repository, branch and
  lane are recorded as they were at the grant, and the envelope and the
  notices take them from here.
  """

  use Ecto.Schema

  schema "session_links" do
    field :a_id, :binary_id
    field :b_id, :binary_id
    field :purpose, :string
    field :a_workspace_type, :string
    field :a_repo, :string
    field :a_branch, :string
    field :a_lane, :string
    field :b_workspace_type, :string
    field :b_repo, :string
    field :b_branch, :string
    field :b_lane, :string
    field :granted_by, :binary_id
    field :rule, :string
    field :ended_at, :utc_datetime_usec
    field :ended_reason, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The other task of the link, seen from `session_id`."
  def peer_id(%__MODULE__{a_id: id, b_id: peer}, id), do: peer
  def peer_id(%__MODULE__{b_id: id, a_id: peer}, id), do: peer

  @doc "What the link recorded of `session_id`'s workspace."
  def workspace(%__MODULE__{a_id: id} = link, id),
    do: %{
      type: link.a_workspace_type,
      repo: link.a_repo,
      branch: link.a_branch,
      lane: link.a_lane
    }

  def workspace(%__MODULE__{b_id: id} = link, id),
    do: %{
      type: link.b_workspace_type,
      repo: link.b_repo,
      branch: link.b_branch,
      lane: link.b_lane
    }
end
