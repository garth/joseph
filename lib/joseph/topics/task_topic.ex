defmodule Joseph.Topics.TaskTopic do
  @moduledoc """
  A topic of a task, kept by name, since a task can outlive the
  conversation that started it. See `Joseph.Topics`.
  """

  use Ecto.Schema

  @primary_key false

  schema "task_topics" do
    field :session_id, :binary_id
    field :name, :string
    field :key, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
