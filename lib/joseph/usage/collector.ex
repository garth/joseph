defmodule Joseph.Usage.Collector do
  @moduledoc """
  Reads the usage sources when there is a reason to, and hands each
  answer to `Joseph.Usage`.

  Every `:interval` (a minute) the collector looks at each harness. A
  harness is active while one of its sessions is in a turn, and for
  `:active_within` (45 minutes) after one last changed
  (`Joseph.Usage.last_active/2`). For an active harness it:

    * reads Claude Code's status line files, which are local, every tick;
    * asks the remote source, Anthropic's usage endpoint, Codex's app
      server or Copilot's headless server, once `:claude_api_every`,
      `:codex_every` or `:copilot_every` (30 minutes) has passed since it
      was last asked.

  A harness with no recent activity is not read at all, and its figures
  stay as they are, shown with their age. `Joseph.Usage.refresh/2` (the
  usage panel opening, Joseph's `get_usage`, or a turn that failed on a
  limit, through `Joseph.Usage.turn_failed/3`) asks the remote sources
  now, active or not.

  Nothing gets past a source's floor, `:claude_api_floor` (15 minutes,
  never less), `:codex_floor` or `:copilot_floor` (10 minutes, never less
  than five): within
  it a request is dropped and the stored figures stand. When a source is
  asked, the time and the end of its floor are written to the harness's
  row first (`Joseph.Usage.put_polled/4`), and a 429 with a longer
  Retry-After moves the end of the floor later. A restart of this process
  or of the server reads both back, so it never asks sooner than it
  would have, and a source never asked before is first asked on the
  first tick that finds its harness active. When the database cannot be
  read, nothing is asked.

  Each remote source is asked in a monitored process of its own, so that
  one that hangs holds up neither the other nor the next tick, and a
  source with a request out is not asked again until it is done. Anything
  that goes wrong while a reading is recorded is logged by the
  exception's name and passed over. Samples are pruned every hour.
  """

  use GenServer

  require Logger

  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeApi, ClaudeCode, Codex, Copilot}
  alias Joseph.Usage.Codex.AppServer

  @longest_wait :timer.hours(6)
  @prune_every :timer.hours(1)
  @first_tick :timer.seconds(10)

  @doc """
  Options: `:name`, `:app_server` (the Codex app server to ask, or
  nil/false for none), `:copilot` (whether to ask Copilot, and the options
  of `Joseph.Usage.Copilot.fetch/1` when a list), `:runtime` (where the status line files are),
  `:claude_api` (options for `ClaudeApi.fetch/1`), and the timings of
  `Joseph.Usage.setting/2`. `interval: nil` starts no timers, for tests,
  which call `tick/2`.
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Looks at every harness as at `now`, and starts the reads that are due.
  Returns the remote sources it started asking. For tests.
  """
  def tick(server \\ __MODULE__, now \\ DateTime.utc_now()),
    do: GenServer.call(server, {:tick, now})

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, :timer.minutes(1))

    if interval do
      Process.send_after(self(), :tick, @first_tick)
      Process.send_after(self(), :prune, :timer.minutes(1))
    end

    timing =
      for key <- [
            :claude_api_every,
            :claude_api_floor,
            :codex_every,
            :codex_floor,
            :copilot_every,
            :copilot_floor,
            :active_within
          ],
          into: %{},
          do: {key, Usage.setting(key, opts)}

    {:ok,
     Map.merge(timing, %{
       interval: interval,
       runtime: Keyword.get(opts, :runtime),
       claude_api: Keyword.get(opts, :claude_api, []),
       app_server: Keyword.get(opts, :app_server) || nil,
       copilot: Keyword.get(opts, :copilot) || nil,
       refresh_wait: Usage.setting(:refresh_wait, opts),
       # Monitor reference => source, for each request out.
       tasks: %{},
       # Callers of `refresh/2` with `wait: true`: {from, sources, timer}.
       waiting: []
     })}
  end

  @impl true
  def handle_call({:tick, now}, _from, state) do
    {started, state} = check(state, now, [])
    {:reply, started, state}
  end

  def handle_call({:refresh, harnesses, true}, from, state) do
    {_started, state} = check(state, DateTime.utc_now(), demanded(harnesses))
    sources = harnesses |> demanded() |> Enum.map(&Usage.remote_source/1)

    if Enum.any?(Map.values(state.tasks), &(&1 in sources)) do
      timer = Process.send_after(self(), {:give_up, from}, state.refresh_wait)
      {:noreply, %{state | waiting: [{from, sources, timer} | state.waiting]}}
    else
      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast({:refresh, harnesses, _wait}, state) do
    {_started, state} = check(state, DateTime.utc_now(), demanded(harnesses))
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    {_started, state} = check(state, DateTime.utc_now(), [])
    Process.send_after(self(), :tick, state.interval)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.tasks, ref) do
    state = %{state | tasks: Map.delete(state.tasks, ref)}
    out = Map.values(state.tasks)

    {done, waiting} =
      Enum.split_with(state.waiting, fn {_from, sources, _timer} ->
        not Enum.any?(sources, &(&1 in out))
      end)

    for {from, _sources, timer} <- done do
      Process.cancel_timer(timer)
      GenServer.reply(from, :ok)
    end

    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info({:give_up, from}, state) do
    {gone, waiting} = Enum.split_with(state.waiting, &(elem(&1, 0) == from))
    for {from, _sources, _timer} <- gone, do: GenServer.reply(from, :ok)
    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info(:prune, state) do
    safely(&Usage.prune/0)
    Process.send_after(self(), :prune, @prune_every)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp demanded(:all), do: ["claude-code", "codex", "copilot"]
  defp demanded(harnesses), do: Enum.filter(harnesses, &Usage.remote_source/1)

  # Reads what is due: the status lines and each remote source whose
  # harness is active or asked for (`demanded`), within its floor.
  defp check(state, now, demanded) do
    claude? = "claude-code" in demanded or active?("claude-code", now, state)
    if claude?, do: collect_status_lines(state.runtime || Joseph.Paths.get(:runtime))

    remotes =
      [{"claude-code", "usage_api", claude?}] ++
        if(state.app_server,
          do: [{"codex", "app_server", "codex" in demanded or active?("codex", now, state)}],
          else: []
        ) ++
        if(state.copilot,
          do: [
            {"copilot", "quota_api", "copilot" in demanded or active?("copilot", now, state)}
          ],
          else: []
        )

    Enum.reduce(remotes, {[], state}, fn {harness, source, reason?}, {started, state} ->
      if reason? and due?(harness, source, now, harness in demanded, state) do
        {started ++ [source], start_poll(state, source, now)}
      else
        {started, state}
      end
    end)
  end

  defp active?(harness, now, state) do
    case safely(fn -> Usage.active?(harness, now, state.active_within) end) do
      {:ok, active?} -> active?
      :error -> false
    end
  end

  # A source is due when no request is out, its floor has passed, and
  # either it was asked for or its interval has passed since it was last
  # asked. Nothing is due when the times cannot be read.
  defp due?(harness, source, now, demanded?, state) do
    every = timing(state, source, :every)

    with false <- source in Map.values(state.tasks),
         {:ok, {not_before, polled_at}} <-
           safely(fn -> {Usage.not_before(harness, source), Usage.polled_at(harness, source)} end) do
      floor_passed? = not_before == nil or DateTime.compare(now, not_before) != :lt

      interval_passed? =
        polled_at == nil or DateTime.diff(now, polled_at, :millisecond) >= every

      floor_passed? and (demanded? or interval_passed?)
    else
      _ -> false
    end
  end

  defp start_poll(state, source, now) do
    floor = timing(state, source, :floor)
    harness = harness(source)

    case safely(fn ->
           Usage.put_polled(harness, source, now, DateTime.add(now, floor, :millisecond))
         end) do
      {:ok, _} ->
        poll =
          case source do
            "usage_api" -> fn -> poll_claude_api(floor, state.claude_api) end
            "app_server" -> fn -> collect_codex(state.app_server) end
            "quota_api" -> fn -> collect_copilot(copilot_options(state.copilot)) end
          end

        # The poll's process counts as the collector's, as a Task's would,
        # so that what the collector may use, it may use too.
        callers = [self() | Process.get(:"$callers", [])]

        {_pid, ref} =
          spawn_monitor(fn ->
            Process.put(:"$callers", callers)
            poll.()
          end)

        %{state | tasks: Map.put(state.tasks, ref, source)}

      :error ->
        state
    end
  end

  defp harness("usage_api"), do: "claude-code"
  defp harness("app_server"), do: "codex"
  defp harness("quota_api"), do: "copilot"

  defp timing(state, "usage_api", :every), do: state.claude_api_every
  defp timing(state, "usage_api", :floor), do: state.claude_api_floor
  defp timing(state, "app_server", :every), do: state.codex_every
  defp timing(state, "app_server", :floor), do: state.codex_floor
  defp timing(state, "quota_api", :every), do: state.copilot_every
  defp timing(state, "quota_api", :floor), do: state.copilot_floor

  defp copilot_options(options) when is_list(options), do: options
  defp copilot_options(_options), do: []

  @doc """
  Asks Anthropic's endpoint once and, when it answers 429 with a
  Retry-After longer than the floor, keeps it from being asked again
  before then. Returns the milliseconds until it may next be asked. The
  floor itself is written by the collector before it calls this. Options
  as `ClaudeApi.fetch/1`.
  """
  def poll_claude_api(floor \\ Usage.setting(:claude_api_floor), opts \\ []) do
    case collect_claude_api(opts) do
      {:error, {:rate_limited, seconds}} when seconds * 1000 > floor ->
        wait = min(:timer.seconds(seconds), @longest_wait)
        at = DateTime.add(DateTime.utc_now(), wait, :millisecond)
        safely(fn -> Usage.put_not_before("claude-code", "usage_api", at) end)
        wait

      _ ->
        floor
    end
  end

  @doc "Reads the newest status line file under `runtime`."
  def collect_status_lines(runtime \\ Joseph.Paths.get(:runtime)) do
    collect("claude-code", "status_line", fn -> ClaudeCode.read_status_lines(runtime) end)
  end

  @doc "Asks Anthropic's usage endpoint. Options as `ClaudeApi.fetch/1`."
  def collect_claude_api(opts \\ []) do
    collect("claude-code", "usage_api", fn -> ClaudeApi.fetch(opts) end)
  end

  @doc "Asks Codex's app server, `server`."
  def collect_codex(server \\ AppServer) do
    collect("codex", "app_server", fn ->
      with {:ok, answer} <- AppServer.read(server),
           do: Codex.rate_limits(answer, DateTime.utc_now())
    end)
  end

  @doc "Asks Copilot's headless server. Options as `Joseph.Usage.Copilot.fetch/1`."
  def collect_copilot(opts \\ []) do
    collect("copilot", "quota_api", fn -> Copilot.fetch(opts) end)
  end

  @doc false
  # A source that raises is an error like any other, known by the
  # exception's name alone, so nothing it held is logged or stored. Public
  # for the tests.
  def collect(harness, source, read) do
    result =
      try do
        read.()
      rescue
        _ -> {:error, :crashed}
      end

    safely(fn ->
      case result do
        {:ok, reading} -> Usage.record(reading)
        :none -> :ok
        {:error, kind} -> Usage.record_error(harness, source, error_kind(kind))
      end
    end)

    result
  end

  # Runs `fun`, and logs anything it raises or exits with by its kind and
  # the exception's name alone.
  defp safely(fun) do
    {:ok, fun.()}
  rescue
    exception ->
      Logger.warning("Usage could not be recorded (#{inspect(exception.__struct__)})")
      :error
  catch
    kind, _reason ->
      Logger.warning("Usage could not be recorded (#{kind})")
      :error
  end

  defp error_kind({:status, code}) when is_integer(code), do: "status #{code}"
  defp error_kind({kind, _detail}) when is_atom(kind), do: kind
  defp error_kind(kind) when is_atom(kind), do: kind
  defp error_kind(_kind), do: :unknown
end
