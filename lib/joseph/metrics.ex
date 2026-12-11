defmodule Joseph.Metrics do
  @moduledoc """
  Periodic measurements of the server's own state, for the metrics in
  `JosephWeb.Telemetry` and so for LiveDashboard.

  `measure/0` runs in `:telemetry_poller` every ten seconds and emits:

    * `[:joseph, :sessions]` with `count`, once for each status but
      `archived`, with the status as `status` in the metadata;
    * `[:joseph, :inputs]` with `queued`, the inputs waiting in every
      session's queue;
    * `[:joseph, :processes]` with `sessions` and `terminals`, the session
      and terminal processes running, `session_mailbox_max`, the longest
      message queue among the session processes, and `dispatcher_mailbox`.

  A measurement that raises is dropped by the poller for good, so the
  database errors that can be passing (a busy or closed database, or a
  test's sandbox) skip one round and nothing else.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.{Input, Session}

  @doc "Takes every measurement once."
  def measure do
    processes()
    database()
  end

  defp database do
    counts =
      Repo.all(
        from s in Session,
          where: s.status != "archived",
          group_by: s.status,
          select: {s.status, count(s.id)}
      )
      |> Map.new()

    for status <- Session.statuses(), status != "archived" do
      :telemetry.execute([:joseph, :sessions], %{count: Map.get(counts, status, 0)}, %{
        status: status
      })
    end

    queued = Repo.aggregate(from(i in Input, where: i.state == "queued"), :count)
    :telemetry.execute([:joseph, :inputs], %{queued: queued}, %{})
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      {:skipped, error}
  end

  defp processes do
    sessions = children(Joseph.Sessions.Supervisor)

    :telemetry.execute(
      [:joseph, :processes],
      %{
        sessions: length(sessions),
        terminals: length(children(Joseph.Terminal.Supervisor)),
        session_mailbox_max: sessions |> Enum.map(&mailbox/1) |> Enum.max(fn -> 0 end),
        dispatcher_mailbox: mailbox(Process.whereis(Joseph.Tasks.Dispatcher))
      },
      %{}
    )
  end

  defp children(supervisor) do
    if Process.whereis(supervisor) do
      for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor), is_pid(pid), do: pid
    else
      []
    end
  end

  defp mailbox(nil), do: 0

  defp mailbox(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> 0
    end
  end
end
