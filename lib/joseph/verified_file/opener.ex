defmodule Joseph.VerifiedFile.Opener do
  @moduledoc """
  The helper processes that open files for `Joseph.VerifiedFile`, kept
  running so that an open costs a line written to a pipe and not a new
  process.

  Each helper is `sh` under GNU `timeout`, in a loop: it reads a path,
  opens it on descriptor 3, says its process ID, and keeps the file open
  until it reads one more line, which `release/1` sends once the caller
  has opened the file through `/proc/<helper>/fd/3`. A path it cannot
  open gets `-`. A helper whose open has not answered within the
  caller's time (a FIFO, which waits for a writer) is killed, and the
  next open starts another; one that has run for `@retire_after` is let
  go when it is next idle, and `timeout` kills any helper after
  `@lifetime`, so none outlives the server for long, even one left
  waiting when the server stopped.

  This process owns every helper and speaks for it: a caller is told the
  helper's process ID, or `:error`, and never gets a message from a
  helper. A caller that ends while it holds a file has it let go. At most
  `@max_helpers` helpers run at once; an open that finds none free waits
  for one, within its time.

  A path with a line break in it cannot be given on a line, so it gets
  `:unavailable`, as every open does while this process is not running,
  and `Joseph.VerifiedFile` then starts a helper for that open alone.
  """

  use GenServer

  require Logger

  @max_helpers 32
  @max_idle 4
  @retire_after 300_000
  @lifetime 600
  # How long a caller may keep a helper's file before it is let go.
  @hold_for 5_000

  @script ~S"""
  exec 2>/dev/null
  while IFS= read -r p; do
    { echo "$$"; IFS= read -r _; } 3<"$p" || echo "-"
  done
  """

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Has a helper open `path` and keep it open: `{:ok, ref, os_pid}`, after
  which the file is at `/proc/<os_pid>/fd/3` until `release(ref)`;
  `:error` when it could not be opened within `timeout` milliseconds; or
  `:unavailable`.
  """
  def hold(path, timeout) when is_binary(path) and is_integer(timeout) do
    cond do
      String.contains?(path, "\n") ->
        :unavailable

      Process.whereis(__MODULE__) == nil ->
        :unavailable

      true ->
        try do
          GenServer.call(__MODULE__, {:hold, path, max(timeout, 0)}, max(timeout, 0) + 1_000)
        catch
          :exit, _reason -> :unavailable
        end
    end
  end

  @doc "Lets go of the file `hold/2` gave."
  def release(ref), do: GenServer.cast(__MODULE__, {:release, ref})

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{idle: [], busy: %{}, queue: :queue.new(), count: 0}}
  end

  @impl true
  def handle_call({:hold, path, timeout}, {caller, _tag} = from, state) do
    ref = make_ref()

    request = %{
      ref: ref,
      path: path,
      from: from,
      monitor: Process.monitor(caller),
      timer: Process.send_after(self(), {:late, ref}, timeout),
      helper: nil,
      phase: :queued
    }

    {:noreply, dispatch(%{state | queue: :queue.in(request, state.queue)})}
  end

  @impl true
  def handle_cast({:release, ref}, state), do: {:noreply, release_held(state, ref)}

  @impl true
  def handle_info({port, {:data, data}}, state) when is_port(port) do
    case find_by_port(state, port) do
      {ref, %{phase: :opening} = request} ->
        [line | _] = String.split(data, "\n", parts: 2)
        {:noreply, answered(state, ref, request, String.trim(line))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, _status}}, state) when is_port(port),
    do: {:noreply, helper_gone(state, port)}

  def handle_info({:EXIT, port, _reason}, state) when is_port(port),
    do: {:noreply, helper_gone(state, port)}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:late, ref}, state) do
    case Map.fetch(state.busy, ref) do
      # The helper's open has not answered: it may wait for ever.
      {:ok, %{phase: :opening} = request} ->
        reply(request, :error)
        kill(request.helper)
        state = %{state | busy: Map.delete(state.busy, ref), count: state.count - 1}
        {:noreply, dispatch(state)}

      {:ok, %{phase: :held}} ->
        {:noreply, release_held(state, ref)}

      :error ->
        {:noreply, drop_queued(state, ref, :error)}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.busy, fn {_ref, request} -> request.monitor == monitor end) do
      {ref, %{phase: :held}} ->
        {:noreply, release_held(state, ref)}

      # The answer still comes, and is then let go.
      {ref, request} ->
        {:noreply, %{state | busy: Map.put(state.busy, ref, %{request | from: nil})}}

      nil ->
        queued = state.queue |> :queue.to_list() |> Enum.find(&(&1.monitor == monitor))
        {:noreply, if(queued, do: drop_queued(state, queued.ref, nil), else: state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The helper said its process ID, or `-`.
  defp answered(state, ref, request, line) do
    case {Integer.parse(line), request.from} do
      {{os_pid, ""}, from} when os_pid > 1 and from != nil ->
        Process.cancel_timer(request.timer)
        reply(request, {:ok, ref, os_pid})
        timer = Process.send_after(self(), {:late, ref}, @hold_for)
        %{state | busy: Map.put(state.busy, ref, %{request | phase: :held, timer: timer})}

      {{os_pid, ""}, nil} when os_pid > 1 ->
        release_held(%{state | busy: Map.put(state.busy, ref, %{request | phase: :held})}, ref)

      _ ->
        Process.cancel_timer(request.timer)
        Process.demonitor(request.monitor, [:flush])
        reply(request, :error)
        state = %{state | busy: Map.delete(state.busy, ref)}
        state |> idle(request.helper) |> dispatch()
    end
  end

  defp release_held(state, ref) do
    case Map.fetch(state.busy, ref) do
      {:ok, %{phase: :held} = request} ->
        Process.cancel_timer(request.timer)
        Process.demonitor(request.monitor, [:flush])
        state = %{state | busy: Map.delete(state.busy, ref)}

        if command(request.helper, "\n") do
          state |> idle(request.helper) |> dispatch()
        else
          kill(request.helper)
          dispatch(%{state | count: state.count - 1})
        end

      _ ->
        state
    end
  end

  # Gives each queued open a helper, while there are any to give.
  defp dispatch(state) do
    case :queue.out(state.queue) do
      {:empty, _queue} ->
        state

      {{:value, request}, queue} ->
        case take_helper(%{state | queue: queue}) do
          {:ok, helper, state} ->
            if command(helper, request.path <> "\n") do
              busy = %{request | helper: helper, phase: :opening}
              dispatch(%{state | busy: Map.put(state.busy, request.ref, busy)})
            else
              kill(helper)

              dispatch(%{
                state
                | queue: :queue.in_r(request, state.queue),
                  count: state.count - 1
              })
            end

          :none ->
            %{state | queue: :queue.in_r(request, queue)}
        end
    end
  end

  defp take_helper(%{idle: [helper | rest]} = state) do
    if System.monotonic_time(:millisecond) - helper.started > @retire_after do
      kill(helper)
      take_helper(%{state | idle: rest, count: state.count - 1})
    else
      {:ok, helper, %{state | idle: rest}}
    end
  end

  defp take_helper(%{idle: [], count: count} = state) when count < @max_helpers do
    case start_helper() do
      {:ok, helper} -> {:ok, helper, %{state | count: count + 1}}
      :error -> :none
    end
  end

  defp take_helper(_state), do: :none

  defp idle(state, helper) do
    if length(state.idle) >= @max_idle do
      kill(helper)
      %{state | count: state.count - 1}
    else
      %{state | idle: [helper | state.idle]}
    end
  end

  defp drop_queued(state, ref, answer) do
    {dropped, kept} = state.queue |> :queue.to_list() |> Enum.split_with(&(&1.ref == ref))

    for request <- dropped do
      Process.cancel_timer(request.timer)
      Process.demonitor(request.monitor, [:flush])
      if answer, do: reply(request, answer)
    end

    %{state | queue: :queue.from_list(kept)}
  end

  defp helper_gone(state, port) do
    case find_by_port(state, port) do
      {ref, request} ->
        Process.cancel_timer(request.timer)
        Process.demonitor(request.monitor, [:flush])
        if request.phase == :opening, do: reply(request, :error)
        dispatch(%{state | busy: Map.delete(state.busy, ref), count: state.count - 1})

      nil ->
        if Enum.any?(state.idle, &(&1.port == port)),
          do: %{state | idle: Enum.reject(state.idle, &(&1.port == port)), count: state.count - 1},
          else: state
    end
  end

  defp find_by_port(state, port),
    do: Enum.find(state.busy, fn {_ref, request} -> request.helper.port == port end)

  defp reply(%{from: nil}, _answer), do: :ok
  defp reply(%{from: from}, answer), do: GenServer.reply(from, answer)

  defp start_helper do
    with sh when is_binary(sh) <- System.find_executable("sh") || existing("/bin/sh") do
      {program, args} =
        case System.find_executable("timeout") do
          nil -> {sh, ["-c", @script]}
          guard -> {guard, ["-s", "KILL", Integer.to_string(@lifetime), sh, "-c", @script]}
        end

      port =
        Port.open({:spawn_executable, program}, [
          :binary,
          :exit_status,
          :use_stdio,
          args: args,
          env: Joseph.ServerEnv.port()
        ])

      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} ->
          {:ok, %{port: port, os_pid: os_pid, started: System.monotonic_time(:millisecond)}}

        _ ->
          :error
      end
    else
      _ -> :error
    end
  rescue
    error ->
      Logger.warning(
        "Could not start a helper to open files: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      :error
  end

  defp existing(path), do: if(File.exists?(path), do: path)

  defp command(helper, data) do
    Port.command(helper.port, data)
    true
  rescue
    _error -> false
  end

  @doc false
  # Kills a helper and closes its port, from the process that owns the
  # port. A process ID is the helper's own only until it exits: the
  # runtime reaps it then, and the kernel may give the ID to another
  # process before the helper's exit status reaches the owner, which is
  # when the port closes. So a helper whose exit status has come (it is
  # taken from the mailbox here), or whose port no longer gives its ID,
  # is not signalled. What is left is the moment between the reap and the
  # exit status arriving, in which the kernel would have to hand the same
  # ID out again, and it goes round every other free ID before it does.
  # Under `timeout` the whole group goes, since
  # killing `timeout` alone would leave its child (`timeout` leads a group
  # of its own, and a group's ID is not reused while any process is in
  # it).
  def kill(%{port: port, os_pid: os_pid}) do
    if running?(port, os_pid) do
      try do
        System.cmd("kill", ["-KILL", "--", "-#{os_pid}", "#{os_pid}"],
          stderr_to_stdout: true,
          env: Joseph.ServerEnv.child()
        )
      rescue
        _error -> :ok
      end
    end

    try do
      Port.close(port)
    rescue
      _error -> :ok
    end

    :ok
  end

  defp running?(port, os_pid) do
    receive do
      {^port, {:exit_status, _status}} -> false
    after
      0 -> Port.info(port, :os_pid) == {:os_pid, os_pid}
    end
  end
end
