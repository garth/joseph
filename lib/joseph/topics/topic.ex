defmodule Joseph.Topics.Topic do
  @moduledoc """
  A topic of one conversation with Joseph: a name, unique within the
  conversation without regard to case (`key`), and the number of the
  colour it is drawn in (`colour`, from 1, or `nil` for General). See
  `Joseph.Topics`.
  """

  use Ecto.Schema

  schema "topics" do
    field :session_id, :binary_id
    field :name, :string
    field :key, :string
    field :colour, :integer

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
