defmodule Joseph.Drafts.Draft do
  @moduledoc "A message the user put aside before sending it."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "drafts" do
    field :body, :string
    field :device, :binary_id

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
