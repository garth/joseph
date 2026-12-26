defmodule Joseph.Tasks.Ending do
  @moduledoc """
  What the server still has to do about a session that has closed
  (`Joseph.Tasks.Endings`). `owed` has a key for each thing left:

    * `"artefacts"`: the artefacts to store, as the task named them, or
      those left after a failed copy, each with its `"tries"`, the time the
      last one was `"tried_at"` and its `"reason"` (`Joseph.Artefacts.copy/3`)
    * `"report"`: `"type"` and `"payload"` of the report to send upstream
    * `"handover"`: for a conversation of Joseph's, the reports it had not
      read, for the next one (`Joseph.Tasks.Handover`), each with its
      `"seq"` and the state it `"was"` in
    * `"inputs"`: `"lost"`, the inputs its agent never read, each with its
      `"seq"` and the state it `"was"` in, `"reason"`, the status the
      session closed with, and `"except"`, the sender not to tell
  """

  use Ecto.Schema

  schema "task_endings" do
    field :session_id, :binary_id
    field :owed, :map

    timestamps(type: :utc_datetime_usec)
  end
end
