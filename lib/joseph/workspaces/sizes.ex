defmodule Joseph.Workspaces.Sizes do
  @moduledoc """
  The size on disk of workspaces, measured away from whoever asks and
  kept for a while, for the workspaces overlay
  (`JosephWeb.WorkspacesComponent`).

  `du` can take seconds on a big repository or a folder of
  `node_modules`, so nothing waits for it. `refresh/2` starts a
  measurement of each path that has none, or one older than `:max_age`,
  and answers at once with the paths now being measured. Each result is
  kept in an ETS table that `lookup/1` reads, and broadcast as
  `{:workspace_size, path, size}` on the topic `subscribe/0` joins. At most
  `:max_jobs` measurements run at once and the rest wait their turn; a
  path already being measured is not measured twice.

  A measurement is `du -s -k -x -P` on the path (`measure/2`), run through
  `Joseph.Command.run/3` with `:timeout`, as the user the server runs as:

    * `-P` never follows a symbolic link, so a link inside a workspace
      counts as the link alone and nothing outside the workspace is
      measured through it. A path that is itself a link is not measured.
    * `-x` stays on the workspace's own filesystem.
    * A folder the server may not read is left out and the figure is
      marked `partial`, which the overlay shows as "at least".

  Configuration, under `config :joseph, :workspace_sizes`: `:max_age`
  (milliseconds a figure is good for, ten minutes by default), `:timeout`
  (for one `du`, two minutes) and `:max_jobs` (two). Tests may also set
  `:server`, the name of the server the overlay asks.
  """

  use GenServer

  require Logger

  alias Joseph.Command

  @topic "workspace_sizes"
  @defaults [max_age: :timer.minutes(10), timeout: :timer.minutes(2), max_jobs: 2, server: nil]
  # Figures for paths nobody has asked about for a day are dropped.
  @forget_after :timer.hours(24)

  @typedoc """
  A measurement: `bytes` on disk (`nil` when it failed), `partial` when
  some folders could not be read, `error` saying why it failed, and `at`,
  the monotonic time in milliseconds it was taken.
  """
  @type size :: %{
          bytes: non_neg_integer() | nil,
          partial: boolean(),
          error: atom() | nil,
          at: integer()
        }

  @doc """
  Options: `:name` (also the ETS table's; this module by default),
  `:measure`, a function of a path that answers as `measure/2` does, and
  any of the settings above, which override the application's.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Subscribes the caller to each new figure, as `{:workspace_size, path, size}`."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "Undoes `subscribe/0`."
  def unsubscribe, do: Phoenix.PubSub.unsubscribe(Joseph.PubSub, @topic)

  @doc "The latest figure for each of `paths` that has one, by path."
  def lookup(paths, name \\ __MODULE__) do
    for path <- paths, [{^path, size}] <- [safe_lookup(name, path)], into: %{}, do: {path, size}
  end

  defp safe_lookup(name, path) do
    :ets.lookup(name, path)
  rescue
    ArgumentError -> []
  end

  @doc """
  Starts measuring each of `paths` whose figure is missing or older than
  `:max_age`, or every one with `force: true`, and returns the set of
  `paths` being measured or waiting to be. Never waits for a measurement.
  """
  def refresh(paths, opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.call(name, {:refresh, Enum.uniq(paths), Keyword.get(opts, :force, false)})
  catch
    :exit, reason ->
      Logger.warning(
        "Workspace sizes are not available: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )

      MapSet.new()
  end

  @doc """
  Measures `path` now, in the caller: `{:ok, bytes, partial?}` or
  `{:error, reason}`. Options: `:timeout` in milliseconds.
  """
  def measure(path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, setting(:timeout))

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> du(path, timeout)
      {:ok, %File.Stat{type: :symlink}} -> {:error, :symlink}
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size, false}
      {:ok, _other} -> {:error, :not_a_directory}
      {:error, :enoent} -> {:error, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp du(path, timeout) do
    # `--` keeps a path that begins with a hyphen a path.
    case Command.run("du", ["-s", "-k", "-x", "-P", "--", path],
           timeout: timeout,
           stderr_to_stdout: true
         ) do
      :timeout ->
        {:error, :timeout}

      {output, status} ->
        case total(output, path) do
          nil -> {:error, :unreadable}
          kilobytes -> {:ok, kilobytes * 1024, status != 0}
        end
    end
  rescue
    error in ErlangError ->
      Logger.warning(
        "du could not be run: " <> Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      {:error, :no_du}
  end

  # The line du writes for the path itself, among any complaints about
  # folders it could not read.
  defp total(output, path) do
    output
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case String.split(line, "\t", parts: 2) do
        [number, ^path] -> parse(number)
        _ -> nil
      end
    end)
  end

  defp parse(number) do
    case Integer.parse(number) do
      {kilobytes, ""} when kilobytes >= 0 -> kilobytes
      _ -> nil
    end
  end

  @doc false
  def setting(key, opts \\ []) do
    Keyword.get_lazy(opts, key, fn ->
      :joseph |> Application.get_env(:workspace_sizes, []) |> Keyword.get(key, @defaults[key])
    end)
  end

  # Server ------------------------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    table = :ets.new(name, [:named_table, :set, :protected, read_concurrency: true])

    {:ok,
     %{
       table: table,
       measure: Keyword.get(opts, :measure, &measure(&1, timeout: setting(:timeout, opts))),
       max_age: setting(:max_age, opts),
       max_jobs: setting(:max_jobs, opts),
       # Monitor reference to path, for the measurements running.
       running: %{},
       # Paths waiting for a turn, oldest first, and the same as a set.
       queue: :queue.new(),
       waiting: MapSet.new(),
       # When each path was last asked about, to forget old ones.
       asked: %{}
     }}
  end

  @impl true
  def handle_call({:refresh, paths, force}, _from, state) do
    now = now()
    state = forget(state, now)
    state = %{state | asked: Enum.reduce(paths, state.asked, &Map.put(&2, &1, now))}

    state =
      paths
      |> Enum.filter(&(force or stale?(state, &1, now)))
      |> Enum.reject(&busy?(state, &1))
      |> Enum.reduce(state, fn path, state ->
        %{state | queue: :queue.in(path, state.queue), waiting: MapSet.put(state.waiting, path)}
      end)
      |> start_jobs()

    {:reply, paths |> Enum.filter(&busy?(state, &1)) |> MapSet.new(), state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.running, ref) do
      {nil, _running} ->
        {:noreply, state}

      {path, running} ->
        size =
          case reason do
            {:measured, {:ok, bytes, partial}} -> %{bytes: bytes, partial: partial, error: nil}
            {:measured, {:error, error}} -> %{bytes: nil, partial: false, error: error}
            _crash -> %{bytes: nil, partial: false, error: :failed}
          end
          |> Map.put(:at, now())

        :ets.insert(state.table, {path, size})
        Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:workspace_size, path, size})
        {:noreply, start_jobs(%{state | running: running})}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp start_jobs(state) do
    if map_size(state.running) < state.max_jobs do
      case :queue.out(state.queue) do
        {{:value, path}, queue} ->
          measure = state.measure
          # The result travels in the exit reason, so a crash is told from
          # a figure and nothing needs linking.
          {_pid, ref} = spawn_monitor(fn -> exit({:measured, measure.(path)}) end)

          start_jobs(%{
            state
            | queue: queue,
              waiting: MapSet.delete(state.waiting, path),
              running: Map.put(state.running, ref, path)
          })

        {:empty, _queue} ->
          state
      end
    else
      state
    end
  end

  defp busy?(state, path),
    do: MapSet.member?(state.waiting, path) or path in Map.values(state.running)

  defp stale?(state, path, now) do
    case :ets.lookup(state.table, path) do
      [{^path, %{at: at}}] -> now - at >= state.max_age
      [] -> true
    end
  end

  defp forget(state, now) do
    {old, kept} = Enum.split_with(state.asked, fn {_path, at} -> now - at > @forget_after end)
    Enum.each(old, fn {path, _at} -> :ets.delete(state.table, path) end)
    %{state | asked: Map.new(kept)}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
