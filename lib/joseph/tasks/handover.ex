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
    Repo.all(
      from e in Ending,
        where: fragment("json_extract(?, '$.handover') IS NOT NULL", e.owed),
        order_by: e.id
    )
  end

  @doc "Whether `ending` still has the reports to hand over that it had when it was read."
  def current?(%Ending{id: id, owed: %{"handover" => reports}}) do
    match?(%Ending{owed: %{"handover" => ^reports}}, Repo.get(Ending, id))
  end

  @doc """
  The reports of `ending` as inputs for the next conversation, in order.
  They are stored text read into a new context, so they are masked.
  """
  def inputs(%Ending{session_id: session_id, owed: %{"handover" => reports}}) do
    was = Map.new(reports, &{&1["seq"], &1["was"]})
    seqs = Map.keys(was)

    from(i in Input, where: i.session_id == ^session_id and i.seq in ^seqs, order_by: i.seq)
    |> Repo.all()
    |> Enum.reject(&settled_question?/1)
    |> Enum.map(fn input ->
      %{
        body: body(input, was[input.seq] != "queued"),
        sender: input.sender,
        idempotency_key: input.idempotency_key
      }
    end)
  end

  # The key is the one `Joseph.Tasks` gives the report of a question.
  defp settled_question?(%Input{idempotency_key: "input_requested:" <> question}) do
    with [task_id, seq] <- String.split(question, ":"),
         %Session{} = task <- Sessions.get_session(task_id),
         %{seq: open} <- Sessions.open_question(task) do
      Integer.to_string(open) != seq
    else
      _ -> true
    end
  end

  defp settled_question?(%Input{}), do: false

  defp body(input, maybe_read?) do
    case Jason.decode(input.body) do
      {:ok, %{} = report} ->
        before = if is_map(report["carried_over"]), do: report["carried_over"], else: %{}

        report
        |> replaces_nothing()
        |> masked()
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

  # As `Joseph.Tasks.report_open_questions/1` masks a question.
  defp masked(report) do
    case Secrets.mask_data(report) do
      {:ok, masked} -> masked
      _ -> Secrets.masked_strings(report)
    end
  end
end
