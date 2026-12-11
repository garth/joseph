defmodule Joseph.ServerStatus do
  @moduledoc """
  The host's CPU load and memory use, for the meters in the page header
  (`JosephWeb.ServerStatusComponent`).

  One process samples for the whole server, however many pages are open:
  every `interval` (`config :joseph, :server_status`, five seconds) it
  reads Erlang's `:os_mon`, keeps the sample in an ETS table that
  `current/0` reads, and broadcasts it as `{:server_status, sample}` on
  the topic that `subscribe/0` joins. With no interval (the tests) it
  never samples by itself.

  CPU is `:cpu_sup.util/0`, the share of time the processors were busy
  since this process last asked, so each sample covers the interval
  before it. Memory is the share of the host's memory in use, which is
  the total less what Linux says is available (`:memsup`), so the page
  cache does not count as used.

  A reading that fails, because `:os_mon` is not running or the host
  does not give the figure, is `nil`, and the header shows a dash. The
  sampler never crashes over it.
  """

  use GenServer

  @topic "server_status"
  @gigabyte 1024 * 1024 * 1024

  defstruct cpu: nil, memory: nil, memory_used: nil, memory_total: nil, at: nil

  @type t :: %__MODULE__{
          cpu: float() | nil,
          memory: float() | nil,
          memory_used: non_neg_integer() | nil,
          memory_total: non_neg_integer() | nil,
          at: DateTime.t() | nil
        }

  @doc """
  Options: `:name` (and the name of the ETS table; `#{inspect(__MODULE__)}`
  by default), `:interval` in milliseconds or `nil`, and `:sources`, a map
  of the zero-arity functions `:cpu` and `:memory` that read the host
  (`os_sources/0` by default).
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Subscribes the caller to each new sample, as `{:server_status, sample}`."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "Sends `sample` to every subscriber."
  def broadcast(%__MODULE__{} = sample),
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:server_status, sample})

  @doc "The latest sample, or an empty one when there is none yet."
  def current(name \\ __MODULE__) do
    case :ets.lookup(name, :sample) do
      [{:sample, sample}] -> sample
      [] -> %__MODULE__{}
    end
  rescue
    ArgumentError -> %__MODULE__{}
  end

  @doc """
  Reads the host once through `sources`. A source that raises, exits or
  answers something unexpected gives `nil` for its figure.
  """
  def sample(sources \\ os_sources()) do
    {used, total} = memory(safely(sources.memory))

    %__MODULE__{
      cpu: cpu(safely(sources.cpu)),
      memory: if(used && total, do: percent(used / total * 100)),
      memory_used: used,
      memory_total: total,
      at: DateTime.utc_now()
    }
  end

  @doc "The sources that read `:os_mon`."
  def os_sources do
    %{cpu: fn -> :cpu_sup.util() end, memory: fn -> :memsup.get_system_memory_data() end}
  end

  @doc "A percentage as the header shows it: \"23%\", or a dash when not known."
  def label(nil), do: "—"
  def label(percent) when is_number(percent), do: "#{round(percent)}%"

  @doc "Bytes in gigabytes to one decimal place: \"37.1 GB\"."
  def gigabytes(bytes) when is_integer(bytes),
    do: :erlang.float_to_binary(bytes / @gigabyte, decimals: 1) <> " GB"

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :name, __MODULE__)
    :ets.new(table, [:named_table, :protected, read_concurrency: true])

    state = %{
      table: table,
      interval: Keyword.get(opts, :interval, interval()),
      sources: Keyword.get(opts, :sources, os_sources())
    }

    # The first reading of cpu_sup covers the time since the host booted,
    # so it is taken and thrown away, and the first sample follows a
    # second later.
    if state.interval do
      safely(state.sources.cpu)
      Process.send_after(self(), :sample, min(state.interval, 1_000))
    end

    {:ok, state}
  end

  @impl true
  def handle_info(:sample, state) do
    sample = sample(state.sources)
    :ets.insert(state.table, {:sample, sample})
    broadcast(sample)
    Process.send_after(self(), :sample, state.interval)
    {:noreply, state}
  end

  defp interval do
    :joseph |> Application.get_env(:server_status, []) |> Keyword.get(:interval, 5_000)
  end

  defp safely(fun) do
    fun.()
  catch
    _kind, _reason -> nil
  end

  defp cpu(busy) when is_number(busy), do: percent(busy)
  defp cpu(_other), do: nil

  defp memory(data) when is_list(data) do
    total = data[:system_total_memory] || data[:total_memory]

    available =
      data[:available_memory] ||
        if data[:free_memory],
          do: data[:free_memory] + (data[:cached_memory] || 0) + (data[:buffered_memory] || 0)

    if is_integer(total) and total > 0 and is_integer(available),
      do: {max(total - available, 0), total},
      else: {nil, nil}
  end

  defp memory(_other), do: {nil, nil}

  defp percent(value), do: value |> max(0.0) |> min(100.0) |> Kernel.*(1.0)
end
