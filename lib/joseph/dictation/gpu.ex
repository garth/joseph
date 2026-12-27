defmodule Joseph.Dictation.GPU do
  @moduledoc """
  The one queue for work on the GPU. Whisper and the local model share
  it, and running both at once made Whisper three times slower and the
  model twice as slow, so jobs run one at a time.

  A job has a kind, which sets its place in the queue:

    * `:final`, a dictation's final Whisper pass, goes first;
    * `:quick`, a question of the quick lane to the local model
      (`Joseph.QuickAnswers`), next. Someone is looking at a locked phone
      for its answer, which has to come in a few seconds, so the checks
      that wait or run give way to it and get `{:error, :busy}`;
    * `:check`, the local model's yes or no on doubtful corrections, then;
    * `:interim`, a pass for live text while the user speaks, last, and it
      is refused with `{:error, :busy}` rather than queued when anything
      is running or waiting.

  Jobs of one kind run in the order they came. A job whose caller has
  gone is dropped before its turn and stopped during it.
  """

  use GenServer

  @kinds [:final, :quick, :check, :interim]

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, opts ++ [name: __MODULE__])

  @doc """
  Runs `fun` when its turn comes and returns what it returns. A job that
  raises or exits returns `{:error, :engine_failed}`. The caller waits up
  to `timeout`.
  """
  def run(kind, fun, timeout \\ 120_000) when kind in @kinds and is_function(fun, 0) do
    GenServer.call(__MODULE__, {:run, kind, fun}, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {:noproc, _} -> fun.()
  end

  @doc "Whether a job is running, and how many wait, by kind. For tests."
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(:ok), do: {:ok, %{running: nil, queue: []}}

  @impl true
  def handle_call({:run, :interim, _fun}, _from, %{running: running, queue: queue} = state)
      when running != nil or queue != [] do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:run, kind, fun}, {pid, _tag} = from, state) do
    state = if kind == :quick, do: drop_checks(state), else: state
    job = %{kind: kind, fun: fun, from: from, monitor: Process.monitor(pid)}
    {:noreply, next(%{state | queue: enqueue(state.queue, job)})}
  end

  def handle_call(:status, _from, state) do
    waiting = Enum.frequencies_by(state.queue, & &1.kind)
    {:reply, %{running: state.running && state.running.kind, waiting: waiting}, state}
  end

  @impl true
  def handle_info({ref, result}, %{running: %{task: %Task{ref: ref}} = job} = state) do
    Process.demonitor(ref, [:flush])
    finish(job, result, state)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{running: %{task: %Task{ref: ref}} = job} = state
      ) do
    finish(job, {:error, :engine_failed}, state)
  end

  # A caller has gone: its job is dropped, and stopped if it is running.
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{running: %{monitor: monitor, task: task}} = state
      ) do
    Task.shutdown(task, :brutal_kill)
    {:noreply, next(%{state | running: nil})}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {:noreply, %{state | queue: Enum.reject(state.queue, &(&1.monitor == monitor))}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp finish(job, result, state) do
    Process.demonitor(job.monitor, [:flush])
    GenServer.reply(job.from, result)
    {:noreply, next(%{state | running: nil})}
  end

  defp drop_checks(%{running: running, queue: queue} = state) do
    {checks, queue} = Enum.split_with(queue, &(&1.kind == :check))
    for job <- checks, do: refuse(job)

    if running && running.kind == :check do
      Task.shutdown(running.task, :brutal_kill)
      refuse(running)
      %{state | running: nil, queue: queue}
    else
      %{state | queue: queue}
    end
  end

  defp refuse(job) do
    Process.demonitor(job.monitor, [:flush])
    GenServer.reply(job.from, {:error, :busy})
  end

  defp next(%{running: nil, queue: [job | rest]} = state) do
    task = Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, job.fun)
    %{state | running: Map.put(job, :task, task), queue: rest}
  end

  defp next(state), do: state

  # After every job of the same kind or a kind that goes before it.
  defp enqueue(queue, job) do
    rank = rank(job.kind)
    {before, rest} = Enum.split_while(queue, &(rank(&1.kind) <= rank))
    before ++ [job | rest]
  end

  defp rank(kind), do: Enum.find_index(@kinds, &(&1 == kind))
end
