defmodule Joseph.Artefacts.Artefact do
  @moduledoc """
  One output of a task, as the task named it when it finished.

  `kind` is `file` or `directory` for something copied into the vault,
  where `vault_path` says where the copy is; `link` for a web address; and
  `note` for anything else, such as a path outside the task's directories
  or a file the server gave up copying.
  """

  use Ecto.Schema

  @kinds ~w(file directory link note)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "artefacts" do
    field :session_id, :binary_id
    field :workspace_id, :binary_id
    field :path, :string
    field :vault_path, :string
    field :kind, :string
    field :summary, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def kinds, do: @kinds
end
