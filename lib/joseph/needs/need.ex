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
    # The first task Joseph said the message is about, and whether the
    # message waits for that task's answer: the task had a question of
    # its own open when the message was sent, and has it still.
    field :task_id, :binary_id
    field :waits, :boolean, default: false
    # When and how it was settled: `answered` (a button), `replied`,
    # `withdrawn` (a later message of Joseph's names it), `replaced` (a
    # later question names it, or waits for the same task's answer) or
    # `task` (the question of the task it waited for is over, or the task
    # was archived). `answer` is what the row then says, and `chosen` the
    # emoji of the button.
    field :settled_at, :utc_datetime_usec
    field :settled_how, :string
    field :answer, :string
    field :chosen, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
