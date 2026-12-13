defmodule Joseph.Topics.Topic do
  @moduledoc """
  A topic of one conversation with Joseph: a name, unique within the
  conversation without regard to case (`key`). See `Joseph.Topics`.
  """

  use Ecto.Schema

  schema "topics" do
    field :session_id, :binary_id
    field :name, :string
    field :key, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
