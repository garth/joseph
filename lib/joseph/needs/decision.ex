defmodule Joseph.Needs.Decision do
  @moduledoc """
  What the user decided from a row of the "Needs you" list, and the
  reference that says which decision it was.

  A row's ID says where a press landed, and nothing about what the row
  said at the time. So every button and every text box in the list also
  submits the row's *decision reference*, `row.decision`, which names what
  the user had in front of them:

      <subject>@<version>;<attempt>
      <subject>@<version>;<attempt>;<state>

  | Row | Subject | Version | State |
  | --- | --- | --- | --- |
  | a pull request | `pr:` and its address | the full hash of its head commit | GitHub's last word |
  | a question of Joseph's | `question:` and the conversation's ID | the number of its message | |
  | a task | `task:` and its ID | the number of the event that asked or stopped | |
  | a paused exchange | `chain:` and its reference | how often it has paused | |

  `attempt` counts the decisions already taken on that version. It is 0 the
  first time. When Joseph has had long enough and nothing came of it, the
  row is back with the next number, so asking again is a decision of its
  own and never an accident. Several pull requests decided together submit
  the references of all of them, with a space between.

  The server compares the references with the list as it stands, in the
  transaction that queues the message (`Joseph.Needs.admit/3`), and takes
  the message only when each is there unchanged. The `input_queued` event
  carries the decision, and a row of the `needs_decisions` table is
  written from it in the same transaction. Its unique index is the last
  guard against taking one decision twice. A question has no row there: it
  is settled in the `needs` table at that moment, which does the same.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "needs_decisions" do
    field :subject, :string
    field :version, :string
    field :attempt, :integer
    # `merge`, `fix`, `resume`, `end`, `reply` or `carry_on`.
    field :action, :string
    # The input that carries it, and when that input was lost on the way:
    # cancelled, dropped or left undelivered.
    field :session_id, :binary_id
    field :input_seq, :integer
    field :lost_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  # What only passes something on decides nothing, and an answer settles
  # its question.
  @claimed ~w(merge fix resume end reply carry_on)

  @doc "The reference of the decision a row asks for."
  def ref(subject, version, attempt \\ 0, state \\ nil) do
    ref = "#{subject}@#{version};#{attempt}"
    if state, do: "#{ref};#{state}", else: ref
  end

  @doc "The references in what a page submitted, in order and each once."
  def split(refs) when is_binary(refs), do: refs |> String.split() |> Enum.uniq()
  def split(_other), do: []

  @doc "The parts of a reference, or `nil` for text that is none."
  def parse(ref) when is_binary(ref) do
    case Regex.run(~r/\A(\S+)@([^\s@;]+);(\d{1,6})(?:;(\w+))?\z/, ref) do
      [_, subject, version, attempt | state] ->
        %{
          subject: subject,
          version: version,
          attempt: String.to_integer(attempt),
          state: List.first(state)
        }

      nil ->
        nil
    end
  end

  def parse(_other), do: nil

  @doc """
  Writes down that the decision in an `input_queued` event was taken, in
  the transaction that inserts the event.
  """
  def claim(%{"action" => action, "refs" => refs}, session_id, input_seq, at)
      when action in @claimed and is_list(refs) do
    for ref <- Enum.uniq(refs), %{subject: subject} = parsed <- [parse(ref)] do
      Repo.insert!(%__MODULE__{
        subject: subject,
        version: parsed.version,
        attempt: parsed.attempt,
        action: action,
        session_id: session_id,
        input_seq: input_seq,
        inserted_at: at
      })
    end

    :ok
  end

  def claim(_decision, _session_id, _input_seq, _at), do: :ok

  @doc "Writes down that the input which carried a decision never arrived."
  def lose(session_id, input_seq, at) do
    Repo.update_all(
      from(d in __MODULE__,
        where: d.session_id == ^session_id and d.input_seq == ^input_seq and is_nil(d.lost_at)
      ),
      set: [lost_at: at]
    )

    :ok
  end

  @doc """
  The decisions taken on `subjects`, by subject and version: how many
  (`:count`), and of the last one the `:action`, when it was taken (`:at`)
  and whether it was `:lost` on the way.
  """
  def taken(subjects) do
    from(d in __MODULE__, where: d.subject in ^Enum.uniq(subjects), order_by: d.attempt)
    |> Repo.all()
    |> Enum.reduce(%{}, fn d, taken ->
      Map.update(taken, {d.subject, d.version}, summary(d, 1), &summary(d, &1.count + 1))
    end)
  end

  defp summary(d, count),
    do: %{action: d.action, at: d.inserted_at, lost: d.lost_at != nil, count: count}

  @doc "The decisions taken between `from` and `to` that reached whoever they were for."
  def between(from, to) do
    Repo.all(
      from d in __MODULE__,
        where: is_nil(d.lost_at) and d.inserted_at > ^from and d.inserted_at <= ^to
    )
  end
end
