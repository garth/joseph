defmodule Joseph.Tasks.Endings do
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

  A task's report waits here while there is nobody to send it to.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Artefacts
  alias Joseph.Failure
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks
  alias Joseph.Tasks.Ending

  @doc """
  Writes down what is owed about `session`, inside the transaction that
  closes it. `owed` takes `:report`, `{type, payload}`; `:artefacts`, the
  list the task gave; `:lost`, the inputs its agent never read, as they
  were before; and `:except`, the sender who need not be told of those.
  Nothing is written when there is nothing to do.
  """
  def record!(%Session{} = session, owed) do
    owed =
      %{}
      |> put("artefacts", owed[:artefacts])
      |> put("report", report(owed[:report]))
      |> put("inputs", inputs(session, owed[:lost], owed[:except]))

    if owed != %{}, do: Repo.insert!(%Ending{session_id: session.id, owed: owed})
    :ok
  end

  defp put(owed, _key, nothing) when nothing in [nil, []], do: owed
  defp put(owed, key, value), do: Map.put(owed, key, value)

  defp report(nil), do: nil
  defp report({type, payload}), do: %{"type" => type, "payload" => payload}

  defp inputs(_session, none, _except) when none in [nil, []], do: nil

  defp inputs(session, lost, except) do
    %{
      "lost" => Enum.map(lost, &%{"seq" => &1.seq, "was" => &1.state}),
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
    # that cannot be stored do not hold back the report. They come first,
    # so that whoever reads the report can usually list what it names.
    problems =
      for {key, step} <- [
            {"artefacts", &store_artefacts/2},
            {"report", &send_report/2},
            {"inputs", &report_inputs/2}
          ],
          {:error, problem} <- [step(session, key, step)],
          uniq: true,
          do: problem

    if problems == [], do: :ok, else: {:error, problems}
  end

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

  @doc "Whether `key` is still owed about the session."
  def owed?(session_id, key) do
    match?(%Ending{owed: %{^key => _}}, Repo.one(owed_by(session_id)))
  end

  # Dated by the end of the task, so that a later attempt writes to the
  # same folder.
  defp store_artefacts(session, artefacts) do
    rows = Artefacts.copy(session, artefacts, session.ended_at || DateTime.utc_now())

    case Sessions.artefacts_stored(session.id, rows) do
      {:ok, _rows} -> :ok
      {:error, reason} -> {:error, "the artefacts were not recorded (#{inspect(reason)})"}
    end
  end

  defp send_report(session, %{"type" => type, "payload" => payload}),
    do: session |> Tasks.report_end(type, payload) |> sent(session)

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
  # one that follows is not told of it.
  defp sent({:error, :nobody_upstream}, %Session{kind: "coordinator"}), do: :ok
  defp sent({:error, :nobody_upstream}, _session), do: {:error, :nobody_upstream}

  defp sent({:error, {:not_accepting_input, status}}, _session),
    do: {:error, "a report was not queued (the session upstream is #{status})"}

  defp sent({:error, _reason}, _session), do: {:error, "a report was not queued"}
end
