defmodule Joseph.Needs.Need do
  @moduledoc """
  A row of the "Needs you" list that the server keeps: a message of
  Joseph's with buttons (`Joseph.Needs`).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "needs" do
    field :kind, :string, default: "question"
    # The message: the conversation it is in and the number of its event.
    field :session_id, :binary_id
    field :seq, :integer
    field :title, :string
    # The first task the message is about, and whether that task waited
    # for an answer when the message was sent.
    field :task_id, :binary_id
    field :waits, :boolean, default: false
    # When and how it was settled: `answered` (a button), `replied`,
    # `withdrawn` (a later message of Joseph's names it), `replaced` (a
    # later question about the same task) or `task` (the task it waited
    # for went on, or was archived). `answer` is what the row then says,
    # and `chosen` the emoji of the button.
    field :settled_at, :utc_datetime_usec
    field :settled_how, :string
    field :answer, :string
    field :chosen, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
