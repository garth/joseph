defmodule Joseph.Tasks.Dispatcher do
  @moduledoc """
  Starts tasks that are waiting in status `queued`, when the policy lets
  them start.

  A task waits while another session holds its workspace, or while
  `delegation.max_concurrent` tasks are already in a turn. Waiting tasks
  start in order of priority, then age. Only tasks that were delegated
  under a policy and have their brief are considered (their
  `config_version` is set), so a session created some other way starts
  when its creator starts it.

  One process does all the starting, so two tasks never take the same
  place. Session processes call `kick/0` when a status changes;
  `dispatch/0` does the same and waits for it.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Joseph.Policy
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}

  @active ~w(starting running waiting_input idle)
  @in_turn ~w(starting running)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Asks for a pass over the waiting tasks, without waiting for it."
  def kick, do: GenServer.cast(__MODULE__, :dispatch)

  @doc "Makes a pass over the waiting tasks and returns when it is done."
  def dispatch, do: GenServer.call(__MODULE__, :dispatch, 30_000)

  @doc """
  Why a waiting task has not started: `{:workspace, session}` when
  `session` holds its workspace, `:max_concurrent`, or `nil`.
  """
  def waiting_for(%Session{} = task, %Policy{} = policy) do
    cond do
      holder = holder(task) -> {:workspace, holder}
      not Policy.room?(policy, in_turn()) -> :max_concurrent
      true -> nil
    end
  end

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call(:dispatch, _from, state) do
    run()
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast(:dispatch, state) do
    run()
    {:noreply, state}
  end

  defp run do
    case Policy.load() do
      {:ok, policy} -> Enum.each(waiting(), &maybe_start(&1, policy))
      {:error, reason} -> Logger.warning("No tasks started: #{inspect(reason_kind(reason))}")
    end
  rescue
    # The next pass picks up whatever this one missed, but a dispatcher
    # that keeps failing has to show in the production log. The test
    # sandbox's ownership error, which only the tests raise between one
    # test and the next, stays out of their output.
    error in DBConnection.OwnershipError ->
      Logger.debug("Dispatch failed: #{Exception.message(error)}")

    error ->
      # Only the kind of failure at warning: a message can carry a task's
      # brief or a call's arguments.
      Logger.warning("Dispatch failed: #{inspect(error.__struct__)}")
      Logger.debug("Dispatch failed: #{Exception.message(error)}")
  catch
    :exit, reason ->
      Logger.warning("Dispatch failed: exit #{exit_shape(reason)}")
      Logger.debug("Dispatch failed: #{inspect(reason, limit: 20, printable_limit: 200)}")
  end

  defp exit_shape({reason, {mod, fun, _}}) when is_atom(mod) and is_atom(fun),
    do: "#{inspect(reason_kind(reason))} in #{inspect(mod)}.#{fun}"

  defp exit_shape(reason), do: inspect(reason_kind(reason))

  defp reason_kind(reason) when is_atom(reason), do: reason
  defp reason_kind(reason) when is_tuple(reason), do: elem(reason, 0) |> reason_kind()
  defp reason_kind(_), do: :other

  defp maybe_start(task, policy) do
    if waiting_for(task, policy) == nil do
      case Sessions.start(task.id) do
        {:ok, _session} ->
          :ok

        {:error, reason} ->
          Logger.warning("Task #{task.id} not started: #{inspect(reason_kind(reason))}")
          Logger.debug("Task #{task.id} not started: #{inspect(reason, limit: 20)}")
      end
    end
  end

  defp waiting do
    Repo.all(
      from s in Session,
        as: :session,
        where: s.status == "queued" and s.kind != "coordinator" and not is_nil(s.config_version),
        # A task is created a moment before its brief is queued.
        where:
          exists(
            from i in Input,
              where: i.session_id == parent_as(:session).id and i.state == "queued",
              select: 1
          ),
        order_by: [desc: s.priority, asc: s.created_at, asc: s.id]
    )
  end

  # The session that holds the task's workspace: one that has started and
  # not finished, or failing that an older task waiting for the same one.
  defp holder(%Session{workspace_id: nil}), do: nil

  defp holder(%Session{} = task) do
    Repo.one(
      from s in Session,
        where: s.workspace_id == ^task.workspace_id and s.id != ^task.id,
        where:
          s.status in @active or
            (s.status == "queued" and
               (s.priority > ^task.priority or
                  (s.priority == ^task.priority and s.created_at < ^task.created_at))),
        order_by: [asc: s.created_at, asc: s.id],
        limit: 1
    )
  end

  defp in_turn do
    Repo.aggregate(
      from(s in Session, where: s.kind != "coordinator" and s.status in @in_turn),
      :count
    )
  end
end
