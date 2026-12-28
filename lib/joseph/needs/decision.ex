defmodule Joseph.Needs.Decision do
  @moduledoc """
  What the user decided from a row of the "Needs you" list, from the press
  until it arrived or was lost.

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
  first time. A row that is back, because the last one was lost or nothing
  came of it, has the next number. So asking again is a decision of its
  own, and a page that still shows the row as it was before cannot make
  one. Several pull requests decided together submit the references of all
  of them, with a space between.

  The same form without a press says what a question of Joseph's stands
  for: the thing and its version as they were when Joseph asked
  (`Joseph.Needs.stands_for/2`).

  ## From the press to the end

  The server compares the references with the list as it stands, in the
  transaction that queues the message (`Joseph.Needs.admit/3`), and takes
  the message only when each is there unchanged. The `input_queued` event
  carries the decision, and a row of the `needs_decisions` table is
  written from it in the same transaction. The table's unique index is the
  last guard against taking one decision twice. An answer to a question is
  written down too when it was sent without a reference, as a reply in the
  message box is.

  From then on the decision follows its input, by the events of the log:

    * *on its way*, until the input is delivered. It holds for as long as
      that takes, also across a restart, so nothing else can be decided
      about the same version meanwhile;
    * *given* (`delivered_at`), once the agent has it. It holds for the
      time that agent has to act on it (`within/1`). If the row is still
      there after that, it is back;
    * *lost* (`lost_at`), when the input was cancelled, dropped or left
      undelivered. It no longer holds, and the row is back at once.

  `holds?/2` is that rule, and the only one that hides a row for something
  the user decided.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "needs_decisions" do
    field :subject, :string
    field :version, :string
    field :attempt, :integer
    # `answer`, `merge`, `fix`, `resume`, `end`, `reply`, `carry_on` or
    # `remark`.
    field :action, :string
    # The input that carries it, and when that input arrived, or was lost
    # on the way: cancelled, dropped or left undelivered.
    field :session_id, :binary_id
    field :input_seq, :integer
    field :delivered_at, :utc_datetime_usec
    field :lost_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  # A merge can wait for the checks of the one before it.
  @acting_on 3600
  # How long an answer may take to reach the task that waits for it, and
  # anything else to have an effect.
  @passing_on 600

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
      when is_binary(action) and is_list(refs) do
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

  @doc "Writes down that the input which carried a decision arrived."
  def deliver(session_id, input_seq, at) do
    Repo.update_all(outstanding(session_id, input_seq), set: [delivered_at: at])
    :ok
  end

  @doc """
  Writes down that the input which carried a decision never arrived, and
  returns the decisions that were lost with it.
  """
  def lose(session_id, input_seq, at) do
    {_count, lost} =
      Repo.update_all(select(outstanding(session_id, input_seq), [d], d), set: [lost_at: at])

    lost
  end

  defp outstanding(session_id, input_seq) do
    from d in __MODULE__,
      where:
        d.session_id == ^session_id and d.input_seq == ^input_seq and is_nil(d.lost_at) and
          is_nil(d.delivered_at)
  end

  @doc """
  The decisions taken on `subjects`: by subject and version, how many
  (`:count`) and of the last one the `:action`, when it was taken (`:at`),
  when it was `:given` and when `:lost` on the way, and the
  `:input` that carried it. By subject alone, the last one of any version,
  with its `:version`.
  """
  def taken(subjects) do
    from(d in __MODULE__,
      where: d.subject in ^Enum.uniq(subjects),
      order_by: [d.inserted_at, d.attempt]
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn d, taken ->
      last = summary(d)

      taken
      |> Map.update({d.subject, d.version}, last, &%{last | count: &1.count + 1})
      |> Map.put(d.subject, last)
    end)
  end

  defp summary(d) do
    %{
      action: d.action,
      version: d.version,
      at: d.inserted_at,
      given: d.delivered_at,
      lost: d.lost_at,
      input: {d.session_id, d.input_seq},
      count: 1
    }
  end

  @doc "How many decisions were taken on `version` of `subject`."
  def count(subject, version) do
    version = to_string(version)

    Repo.aggregate(
      from(d in __MODULE__, where: d.subject == ^subject and d.version == ^version),
      :count
    )
  end

  @doc """
  Whether a decision, as `taken/1` gives it, still holds at `now`, so that
  the row it was taken from has nothing to ask.
  """
  def holds?(nil, _now), do: false
  def holds?(%{lost: %DateTime{}}, _now), do: false
  def holds?(%{given: nil}, _now), do: true
  def holds?(%{action: action, given: at}, now), do: DateTime.diff(now, at) < within(action)

  @doc "How many seconds whoever was given a decision has to act on it."
  def within(action) when action in ["merge", "fix"], do: @acting_on
  def within(_action), do: @passing_on

  @doc """
  The questions whose answer still holds at `now`, each as `{session_id,
  seq}` of its message.
  """
  def answered(now) do
    since = DateTime.add(now, -@passing_on, :second)

    from(d in __MODULE__,
      where:
        d.action == "answer" and is_nil(d.lost_at) and
          (is_nil(d.delivered_at) or d.delivered_at > ^since),
      select: {d.subject, d.version}
    )
    |> Repo.all()
    |> Enum.map(fn {"question:" <> session, seq} -> {session, String.to_integer(seq)} end)
  end

  @doc "Whether the time to act on a decision ran out between `earlier` and `now`."
  def ran_out?(earlier, now) do
    Repo.all(
      from d in __MODULE__,
        where:
          is_nil(d.lost_at) and
            d.delivered_at > ^DateTime.add(earlier, -@acting_on, :second) and
            d.delivered_at <= ^now
    )
    |> Enum.any?(fn d ->
      over = DateTime.add(d.delivered_at, within(d.action), :second)
      DateTime.compare(over, earlier) == :gt and DateTime.compare(over, now) != :gt
    end)
  end

  @doc """
  The queued inputs of the task `id` that answer something it has since
  asked anew: a reply or a "carry on" from a row, about an event before
  the task's last question. Such an input would be read as the answer to
  that question.
  """
  def outdated(id) do
    asked =
      Repo.one(
        from e in Joseph.Sessions.Event,
          where: e.session_id == ^id and e.type == "input_requested",
          select: max(e.seq)
      )

    from(d in __MODULE__,
      join: i in Joseph.Sessions.Input,
      on: i.session_id == d.session_id and i.seq == d.input_seq,
      where:
        d.session_id == ^id and d.subject == ^("task:" <> id) and is_nil(d.lost_at) and
          is_nil(d.delivered_at) and i.state == "queued",
      order_by: i.seq,
      select: {d.version, i}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {version, input} ->
      if asked != nil and String.to_integer(version) < asked, do: [input], else: []
    end)
  end
end
