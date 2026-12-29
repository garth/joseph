defmodule Joseph.Needs.Need do
  @moduledoc """
  A row of the "Needs you" list that the server keeps (`Joseph.Needs`): a
  message of Joseph's with buttons, or the pull request of a task.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "needs" do
    field :kind, :string, default: "question"
    # The message: the conversation it is in and the number of its event.
    # A row of kind `pull_request` has the task and 0 here, the address as
    # its title, GitHub's last word in `state` and the full hash of the
    # commit that word is about in `head`.
    field :session_id, :binary_id
    field :seq, :integer
    field :title, :string
    # The first task Joseph said the message is about, and whether the
    # message waits for that task's answer: the task had a question of
    # its own open when the message was sent, and has it still.
    field :task_id, :binary_id
    field :waits, :boolean, default: false
    # The keys of the matters a question puts to the user (`Joseph.Needs`):
    # its own, and with it that of the task's question it waits for or of
    # each pull request it names.
    field :keys, {:array, :string}, default: []
    # Whether Joseph is still to be told that the question closed without
    # an answer.
    field :owed, :boolean, default: false
    # When and how it was settled: `answered` (a button), `replied`,
    # `withdrawn` (a later message of Joseph's names it), `replaced` (a
    # later question names it, or waits for the same task's answer),
    # `task` (the question of the task it waited for is over, or the task
    # was archived), `pull_request` (the pull request it names was merged
    # or closed, or has other commits now), `settled` (Joseph closed it,
    # with a few words on how it ended) or `lapsed` (an optional question
    # nobody answered in time). `answer` is what the row then says, and
    # `chosen` the emoji of the button.
    field :settled_at, :utc_datetime_usec
    field :settled_how, :string
    field :answer, :string
    field :chosen, :string
    # A row with a date in `until` is in Later: it comes back then, sooner
    # when the task `until_task` ends or the pull request of the task
    # `until_pr` is merged or closed, and for a condition in words
    # (`until_words`) when the user says so. A row with a `default`, what
    # Joseph does without an answer, is optional and lapses at `until`.
    field :until, :utc_datetime_usec
    field :until_task, :binary_id
    field :until_pr, :binary_id
    field :state, :string
    field :head, :string
    field :until_words, :string
    field :default, :string
    # When it came back from Later, which its age is counted from.
    field :back_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
