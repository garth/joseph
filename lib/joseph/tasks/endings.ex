defmodule Joseph.Tasks.Endings do
  # How often a copy that fails is tried, and the seconds after the end of
  # a task that its report waits for one.
  @copy_tries 5
  @report_wait 5 * 60

  @moduledoc """
  Sees to it that a session which has closed also gets its artefacts
  stored, its report sent and the senders of its lost inputs told.

  The transaction that closes a session writes down, in `task_endings`,
  everything that is still to be done about it (`record!/2`). A session
  can therefore not be `completed`, `failed` or `cancelled` with nothing
  to show that the rest is missing. `settle/2` then does it and crosses
  each thing off as it is done; the row goes with the last of them.

  Whoever closed the session settles it at once. If that fails, or the
  server stops first, `Joseph.Tasks.Endings.Watch` does it: when the
  server starts and every half minute. A repeated `complete_task` or
  `fail_task` settles what is left as well.

  Doing a thing twice changes nothing. The rows of the artefacts are
  written in one transaction with their event and their crossing off, and
  files copied by an attempt that was cut short are written over. A report
  has an idempotency key, and none is sent when any session was already
  sent it, so that a reset of Joseph's conversation between two attempts
  does not lead to a second one. Only one process at a time settles a
  session.

  A task's report waits here while there is nobody to send it to. So do the
  reports that a conversation of Joseph's had not read when it ended, for
  the conversation that follows it (`Joseph.Tasks.Handover`).

  An artefact that could not be copied is tried again at every check, up
  to #{@copy_tries} times in all, and its task's files stay meanwhile. A
  repeated `complete_task` tries again too, but tries in quick succession
  count as one. The report waits for that, #{div(@report_wait, 60)} minutes at most, so that it can say what became of
  the artefact. One that is given up is recorded as a `note`, with the
  reason in the `artefacts_stored` event, and the report names it under
  what needs attention.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Artefacts
  alias Joseph.Failure
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks
  alias Joseph.Tasks.{Ending, Handover}

  @doc """
  Writes down what is owed about `session`, inside the transaction that
  closes it. `owed` takes `:report`, `{type, payload}`; `:artefacts`, the
  list the task gave; `:lost`, the inputs its agent never read, as they
  were before; and `:except`, the sender who need not be told of those.
  The reports among the lost inputs of a conversation of Joseph's are owed
  to the next one. Nothing is written when there is nothing to do.
  """
  def record!(%Session{} = session, owed) do
    {reports, lost} = split(session, owed[:lost] || [])

    owed =
      %{}
      |> put("artefacts", owed[:artefacts] && Enum.map(owed[:artefacts], &named_by_task/1))
      |> put("report", report(owed[:report]))
      |> put("handover", Enum.map(reports, &lost/1))
      |> put("inputs", inputs(session, lost, owed[:except]))

    if owed != %{}, do: Repo.insert!(%Ending{session_id: session.id, owed: owed})
    :ok
  end

  defp put(owed, _key, nothing) when nothing in [nil, []], do: owed
  defp put(owed, key, value), do: Map.put(owed, key, value)

  # Only what the task has to say of an artefact. The rest of an entry,
  # such as its tries, is the server's own.
  defp named_by_task(%{} = artefact),
    do: Map.take(artefact, [:path, :summary, "path", "summary"])

  defp named_by_task(artefact), do: artefact

  defp report(nil), do: nil
  defp report({type, payload}), do: %{"type" => type, "payload" => payload}

  defp split(%Session{kind: "coordinator"}, lost), do: Handover.split(lost)
  defp split(_session, lost), do: {[], lost}

  defp lost(input), do: %{"seq" => input.seq, "was" => input.state}

  defp inputs(_session, [], _except), do: nil

  defp inputs(session, lost, except) do
    %{
      "lost" => Enum.map(lost, &lost/1),
      "reason" => session.status,
      "except" => except
    }
  end

  @doc """
  A query for the ids of the sessions whose artefacts are not stored yet,
  so whose files have to stay.
  """
  def awaiting_artefacts do
    from e in Ending,
      where: fragment("json_extract(?, '$.artefacts') IS NOT NULL", e.owed),
      select: e.session_id
  end

  @doc """
  Does what is left to do about a closed session. Never raises: what
  fails is logged and stays owed. `tries` is how many more times to ask
  for the session while another process is settling it.
  """
  def settle(session_id, tries \\ 0) do
    case attempt(session_id, tries) do
      {:error, problems} -> log(session_id, problems)
      _settled_or_busy -> :ok
    end

    :ok
  end

  @doc """
  Settles every session with something owed. `seen` is what the last call
  returned: the problems it met, by session, which are not logged again.
  """
  def check(seen \\ %{}) do
    for id <- Repo.all(from e in Ending, order_by: e.id, select: e.session_id),
        {:error, problems} <- [attempt(id, 0)],
        into: %{} do
      if seen[id] != problems, do: log(id, problems)
      {id, problems}
    end
  end

  # A task with nobody to report to waits for Joseph to be started, which
  # is no fault.
  defp log(session_id, problems) do
    for problem <- problems, problem != :nobody_upstream do
      Logger.warning(
        "The end of #{session_id} is not settled and will be tried again: #{problem}"
      )
    end
  end

  defp attempt(session_id, tries) do
    if Repo.exists?(owed_by(session_id)) do
      # The lock is let go when the process that holds it stops.
      :global.trans(
        {{__MODULE__, session_id}, self()},
        fn -> steps(session_id) end,
        [node()],
        tries
      )
    else
      :ok
    end
  catch
    kind, reason -> {:error, [Failure.describe(kind, reason, __STACKTRACE__)]}
  end

  defp steps(session_id) do
    session = Sessions.get_session(session_id)

    # Each is tried whatever became of the one before, so that artefacts
    # that cannot be recorded do not hold back the report. They come first,
    # so that whoever reads the report can usually list what it names. One
    # that could not be copied does hold the report back for a while.
    {stored, uncopied} =
      case step(session, "artefacts", &store_artefacts/2) do
        {:uncopied, problem, paths} -> {{:error, problem}, paths}
        result -> {result, []}
      end

    reported =
      if uncopied != [] and waiting?(session),
        do: :ok,
        else: step(session, "report", &send_report(&1, &2, uncopied))

    results = [
      stored,
      reported,
      step(session, "handover", &hand_over/2),
      step(session, "inputs", &report_inputs/2)
    ]

    case Enum.uniq(for {:error, problem} <- results, do: problem) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  defp waiting?(%Session{ended_at: nil}), do: false

  defp waiting?(%Session{ended_at: ended_at}),
    do: DateTime.diff(DateTime.utc_now(), ended_at) < @report_wait

  defp step(session, key, step) do
    case Repo.one(owed_by(session.id)) do
      %Ending{owed: %{^key => owed}} ->
        with :ok <- step.(session, owed), do: cross_off!(session.id, key)

      _done ->
        :ok
    end
  catch
    kind, reason -> {:error, Failure.describe(kind, reason, __STACKTRACE__)}
  end

  defp owed_by(session_id), do: from(e in Ending, where: e.session_id == ^session_id)

  @doc """
  Crosses `key` off what is owed about the session, and deletes the row
  with the last of it. The session's own process calls it for the
  artefacts, in the transaction that records them.
  """
  def cross_off!(session_id, key) do
    {:ok, _} =
      Repo.transaction(fn ->
        with %Ending{} = ending <- Repo.one(owed_by(session_id)) do
          case Map.delete(ending.owed, key) do
            left when left == %{} -> Repo.delete!(ending)
            left -> ending |> Ecto.Changeset.change(owed: left) |> Repo.update!()
          end
        end
      end)

    :ok
  end

  @doc "What is still owed about the session under `key`, or `nil`."
  def owed(session_id, key) do
    with %Ending{owed: owed} <- Repo.one(owed_by(session_id)), do: owed[key]
  end

  # Dated by the end of the task, so that a later attempt writes to the
  # same folder. What was copied is recorded at once, and what was not
  # stays owed with the number of tries.
  defp store_artefacts(session, artefacts) do
    {rows, failed} =
      Artefacts.copy(session, artefacts, session.ended_at || DateTime.utc_now())

    {given_up, left} = Enum.split_with(failed, &(&1["tries"] >= @copy_tries))
    rows = rows ++ Enum.map(given_up, &Artefacts.given_up(session, &1))
    outcome = %{owed: artefacts, rows: rows, given_up: given_up, left: left}

    recorded = record(session, outcome)
    if recorded == :ok, do: log_given_up(session, given_up)
    # Until it is recorded that they are given up, they are tried again.
    uncopied = if recorded == :ok, do: left, else: failed

    case {recorded, uncopied} do
      {recorded, []} -> recorded
      {:ok, _} -> {:uncopied, uncopied_problem(uncopied), paths(uncopied)}
      {{:error, problem}, _} -> {:uncopied, problem, paths(uncopied)}
    end
  end

  defp record(session, outcome) do
    case Sessions.artefacts_stored(session.id, outcome) do
      {:ok, _rows} -> :ok
      {:error, reason} -> {:error, "the artefacts were not recorded (#{Failure.name(reason)})"}
    end
  catch
    kind, reason -> {:error, Failure.describe(kind, reason, __STACKTRACE__)}
  end

  defp uncopied_problem(failed), do: "an artefact could not be copied (#{reasons(failed)})"

  defp log_given_up(_session, []), do: :ok

  defp log_given_up(session, given_up) do
    Logger.warning(
      "#{Tasks.count(length(given_up), "artefact")} of #{session.id} could not be copied " <>
        "in #{@copy_tries} tries and will not be tried again: #{reasons(given_up)}"
    )
  end

  defp reasons(failed), do: failed |> Enum.map(& &1["reason"]) |> Enum.uniq() |> Enum.join("; ")
  defp paths(failed), do: Enum.map(failed, & &1["path"])

  @doc """
  Adds to the report the session still owes, if it does, that these
  artefacts could not be stored. The session's own process calls it in the
  transaction that records them.
  """
  def report_given_up!(_session_id, []), do: :ok

  def report_given_up!(session_id, given_up) do
    with %Ending{owed: %{"report" => report}} = ending <- Repo.one(owed_by(session_id)) do
      text =
        "The server could not copy #{named(paths(given_up))} to the artefact store, and has " <>
          "stopped trying (#{reasons(given_up)}). What is left of it is only where the task " <>
          "worked, and goes when those files are cleaned up."

      report = Map.update!(report, "payload", &attention(&1, text))
      ending |> Ecto.Changeset.change(owed: %{ending.owed | "report" => report}) |> Repo.update!()
    end

    :ok
  end

  defp attention(payload, text) do
    Map.update(payload, "needs_attention", [text], &(List.wrap(&1) ++ [text]))
  end

  defp named(paths), do: Enum.map_join(paths, ", ", &"`#{&1}`")

  @doc """
  Leaves `entries` as the artefacts still owed about the session, or
  crosses the artefacts off when there are none.
  """
  def leave_artefacts!(session_id, []), do: cross_off!(session_id, "artefacts")

  def leave_artefacts!(session_id, entries) do
    ending = Repo.one!(owed_by(session_id))
    owed = %{ending.owed | "artefacts" => entries}
    ending |> Ecto.Changeset.change(owed: owed) |> Repo.update!()
    :ok
  end

  # A report that has waited long enough goes without the artefacts that
  # are still being tried, and says so. Nothing follows it, so it says
  # where to look for what became of them.
  defp send_report(session, %{"type" => type, "payload" => payload}, uncopied) do
    payload =
      if uncopied == [] do
        payload
      else
        attention(
          payload,
          "The server has not been able to copy #{named(uncopied)} to the artefact store " <>
            "yet. It tries a few times more and then stops, and sends no word of how that " <>
            "ended: list_artefacts shows each one as a file or directory once it is copied, " <>
            "and as a note if it was given up."
        )
      end

    session |> Tasks.report_end(type, payload) |> sent(session)
  end

  # The conversation in use takes them all, those of other conversations
  # that have ended included, and crosses them off itself.
  defp hand_over(_session, _reports) do
    case Sessions.coordinator() do
      nil -> {:error, :nobody_upstream}
      %Session{id: id} -> Sessions.take_over_reports(id)
    end
  end

  defp report_inputs(session, %{"lost" => lost, "reason" => reason} = owed) do
    was = Map.new(lost, &{&1["seq"], &1["was"]})
    seqs = Map.keys(was)

    inputs =
      Repo.all(
        from i in Input,
          where: i.session_id == ^session.id and i.seq in ^seqs,
          order_by: i.seq
      )

    session
    |> Tasks.report_undelivered(
      Enum.map(inputs, &%{&1 | state: was[&1.seq]}),
      reason,
      owed["except"]
    )
    |> sent(session)
  end

  defp sent(:ok, _session), do: :ok

  # An ended conversation of Joseph's has nobody upstream of it, and the
  # one that follows is not told of its end.
  defp sent({:error, :nobody_upstream}, %Session{kind: "coordinator"}), do: :ok
  defp sent({:error, :nobody_upstream}, _session), do: {:error, :nobody_upstream}

  defp sent({:error, {:not_accepting_input, status}}, _session),
    do: {:error, "a report was not queued (the session upstream is #{status})"}

  defp sent({:error, _reason}, _session), do: {:error, "a report was not queued"}
end
