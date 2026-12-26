defmodule Joseph.Tasks.Handover do
  @moduledoc """
  The reports that Joseph's conversation had not read when it ended, on
  their way to the next one.

  The transaction that ends the conversation writes them down in
  `task_endings`, under `"handover"` (`Joseph.Tasks.Endings.record!/2`).
  The conversation in use takes them in its own process
  (`Joseph.Sessions.take_over_reports/1`): one transaction queues them, in
  the order they had, and crosses them off. So each is given once,
  whatever stops or fails in between.

  A report is anything a task, a schedule, a widget or the server sent.
  Two kinds of input are none, and stay with the conversation they were
  sent to: what the user wrote, which is theirs to send again, and the
  server's request to file that conversation's own messages under topics.
  A report the agent had is not given again either.

  Each keeps its sender and its key, so a sender that repeats itself is
  still recognised. `carried_over` is added to it: when it was first
  reported, and whether the last conversation may have read it, which
  nobody can say of one given to the agent in the middle of a turn or
  typed in with no answer from tmux. A question that has been settled
  since is left out, because an answer to it would reach a task that asks
  nothing.

  One rule keeps the order when a hand-over fails or something arrives
  first: until every report owed has been handed over, Joseph's agent is
  given what the user writes and nothing else. A report that arrives
  meanwhile is queued and waits behind those that are owed, and one that is
  itself owed is not queued a second time. So a failing hand-over never
  holds up the user, and no report overtakes an older one.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Secrets
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks.Ending
  alias Joseph.Topics.Backfill

  @doc "Splits a conversation's lost inputs into `{reports, others}`."
  def split(inputs), do: Enum.split_with(inputs, &report?/1)

  defp report?(%Input{sender: "user"}), do: false
  defp report?(%Input{sender: "server"} = input), do: not Backfill.request?(input)
  defp report?(%Input{}), do: true

  @doc "What ended conversations have left to hand over, the oldest first."
  def waiting do
    Repo.all(from e in Ending, where: ^handing_over(), order_by: e.id)
  end

  @doc "Whether `ending` still has the reports to hand over that it had when it was read."
  def current?(%Ending{id: id, owed: %{"handover" => reports}}) do
    match?(%Ending{owed: %{"handover" => ^reports}}, Repo.get(Ending, id))
  end

  @doc """
  Whether an ended conversation still has reports to hand over. Until it
  has none, the conversation in use gives its agent only what the user
  wrote.
  """
  def owed?, do: Repo.exists?(from e in Ending, where: ^handing_over())

  defp handing_over,
    do: dynamic([e], fragment("json_extract(?, '$.handover') IS NOT NULL", e.owed))

  @doc """
  The input that `sender` sent under `key`, if it is among the reports
  still to be handed over, or `nil`.
  """
  def owed_input(sender, key) do
    Repo.one(
      from i in Input,
        join: e in Ending,
        on: e.session_id == i.session_id,
        where: i.sender == ^sender and i.idempotency_key == ^key,
        where:
          fragment(
            "? IN (SELECT json_extract(value, '$.seq') FROM json_each(?, '$.handover'))",
            i.seq,
            e.owed
          ),
        limit: 1
    )
  end

  @doc """
  The reports of `ending` as inputs for the next conversation, in order.
  They are stored text read into a new context, so they are masked.
  Whether a question among them is still open is for `settled?/1` to say,
  at the moment they are queued.
  """
  def inputs(%Ending{session_id: session_id, owed: %{"handover" => reports}}) do
    was = Map.new(reports, &{&1["seq"], &1["was"]})

    for input <- session_id |> Sessions.inputs_at(Map.keys(was)) |> oldest_first() do
      %{
        body: body(input, was[input.seq] != "queued"),
        sender: input.sender,
        idempotency_key: input.idempotency_key
      }
    end
  end

  # What that conversation had itself been handed is older than the rest,
  # though it can have come into its queue later.
  defp oldest_first(inputs), do: Enum.sort_by(inputs, &{not &1.carried_over, &1.seq})

  @doc """
  Whether a report is a question that has been answered or replaced since
  it was asked. The key is the one `Joseph.Tasks` gives such a report.
  """
  def settled?(%{idempotency_key: "input_requested:" <> question}) do
    with [task_id, seq] <- String.split(question, ":"),
         %Session{} = task <- Sessions.get_session(task_id),
         %{seq: open} <- Sessions.open_question(task) do
      Integer.to_string(open) != seq
    else
      _ -> true
    end
  end

  def settled?(%{}), do: false

  defp body(input, maybe_read?) do
    case Jason.decode(input.body) do
      {:ok, %{} = report} ->
        before = if is_map(report["carried_over"]), do: report["carried_over"], else: %{}

        report
        |> replaces_nothing()
        |> masked(input)
        |> Map.put("carried_over", %{
          reported_at: before["reported_at"] || input.inserted_at,
          may_have_been_read: maybe_read? or before["may_have_been_read"] == true
        })
        |> Jason.encode!()

      _ ->
        Secrets.masked(input.body)
    end
  end

  # The next conversation has not heard the question this one replaced,
  # which is settled and not handed over.
  defp replaces_nothing(%{"type" => "input_requested", "payload" => %{} = payload} = report),
    do: %{report | "payload" => Map.delete(payload, "replaces_open_question")}

  defp replaces_nothing(report), do: report

  # Some of a report's fields are the task's own, so only a scan of the
  # whole can say which values its names give away. A report that cannot be
  # scanned so is withheld: what is left is its type and who sent it, which
  # are the server's words.
  defp masked(report, input) do
    case Secrets.mask_data(report) do
      {:ok, masked} ->
        masked

      {:error, _reason} ->
        withheld = %{
          "type" => report["type"],
          "sender" => input.sender,
          "withheld" => withheld()
        }

        case input.sender do
          "session/" <> id -> Map.put(withheld, "task", %{"id" => id})
          _ -> withheld
        end
    end
  end

  @doc "What a report says in place of a payload that could not be masked."
  def withheld do
    "The server could not check this report for secrets, so what it said is left out. " <>
      "Look at the task or the schedule it came from."
  end
end
