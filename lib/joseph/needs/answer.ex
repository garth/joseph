defmodule Joseph.Needs.Answer do
  @moduledoc """
  The answer a matter has: which input carries it, what it said, and what
  is known of its arrival. `Joseph.Needs` says what a matter is.

  Every row is written from an event of the session the answer was sent
  to, in the transaction that inserts the event:

    * `input_queued` with `answers` in its payload claims the keys named
      there (`claim!/2`): the state is `answered`;
    * `input_delivered` puts the time in `delivered_at`;
    * `input_unconfirmed`, `input_cancelled`, `input_dropped` and
      `input_undelivered` make it `unclear`: the words may not have
      arrived, and the matter is the user's again (`Joseph.Needs`);
    * `closed` is the end of a row, when the matter is over or has another
      answer. A closed row takes part in nothing.

  A unique index on `key`, over the rows that are not closed, lets a
  matter have one answer at a time.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.Input

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "needs_answers" do
    field :key, :string
    field :state, :string, default: "answered"
    # The input that carries it. Once Joseph passes the user's answer on to
    # a task, that is the input the task is sent.
    field :session_id, :binary_id
    field :input_seq, :integer
    # What the user said, the button's emoji, and the question in full.
    field :words, :string
    field :chosen, :string
    field :question, :string
    field :delivered_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "The answers that are not closed: all, or those to one of `keys`."
  def live, do: from(a in __MODULE__, where: a.state != "closed")

  def live(keys) do
    keys = keys |> List.wrap() |> Enum.reject(&is_nil/1)
    where(live(), [a], a.key in ^keys)
  end

  @doc "The answers to one of `keys` that have reached the agent."
  def had(keys), do: where(live(keys), [a], not is_nil(a.delivered_at))

  @doc "The live answers that the input `seq` of `session_id` carries."
  def carried(session_id, seq), do: where(sent_as(session_id, seq), [a], a.state != "closed")

  @doc "The answers that the input `seq` of `session_id` was sent as, closed ones too."
  def sent_as(session_id, seq),
    do: where(__MODULE__, [a], a.session_id == ^session_id and a.input_seq == ^seq)

  @doc "The live answers that are not known to have arrived: unclear, or on their way."
  def open, do: where(live(), [a], is_nil(a.delivered_at))

  @doc "The answers on their way."
  def under_way, do: where(open(), [a], a.state == "answered")

  @doc "Whether the input of `answer` is still held as not known to have arrived."
  def held?(%__MODULE__{session_id: id, input_seq: seq}) do
    Repo.exists?(
      from i in Input, where: i.session_id == ^id and i.seq == ^seq and i.state == "unconfirmed"
    )
  end

  @doc """
  Writes that the input of `answer`, a map with the fields but the key,
  answers `keys`. An unclear answer to one of them gives way, and so does
  one that has reached Joseph when this one passes it on to the task: the
  user's words are kept then.
  """
  def claim!(keys, answer) do
    for key <- keys do
      before = Repo.one(live(key))
      if before, do: close(live(key))

      passed_on =
        if match?(%{state: "answered"}, before),
          do: Map.take(before, [:words, :chosen]),
          else: %{}

      Repo.insert!(struct!(__MODULE__, answer |> Map.merge(passed_on) |> Map.put(:key, key)))
    end
  end

  @doc "Closes the answers of `query`."
  def close(query), do: Repo.update_all(query, set: [state: "closed"])
end
