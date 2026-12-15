defmodule JosephWeb.Markdown.Cache do
  @moduledoc """
  Keeps the HTML of the messages `JosephWeb.Markdown.to_html/1` has
  rendered, so that a text is rendered once and not on every load of every
  page that shows it. A long conversation is drawn twice for each visit,
  for the page and again when its LiveView connects, and rendering its
  Markdown was most of the server's work both times.

  The HTML is in an ETS table that every process reads for itself, under
  a key the renderer makes from the text and from everything else the
  result depends on. Nothing ever makes an entry wrong, so none is
  invalidated. The table holds `:max_bytes` of HTML at most (32 MB unless
  given); past that, the process that owns it drops the entries read
  longest ago until a quarter of the room is free. A result larger than
  an eighth of the room is given back and not kept.

  Where the cache is not running (`mix run --no-start`), `fetch/3` renders
  every time.
  """

  use GenServer

  @default_max_bytes 32 * 1024 * 1024

  @doc """
  Starts a cache. Options: `:name`, which names both the process and its
  table (this module unless given), and `:max_bytes`.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The HTML kept under `key`, as `{:ok, html}`. With nothing kept, `render`
  is called: its `{:ok, iodata}` is kept, as a binary, and given back, and
  anything else it gives is returned as it is and not kept.
  """
  def fetch(cache \\ __MODULE__, key, render) when is_binary(key) and is_function(render, 0) do
    case lookup(cache, key) do
      {:ok, html} ->
        {:ok, html}

      :miss ->
        case render.() do
          {:ok, html} ->
            html = IO.iodata_to_binary(html)
            keep(cache, key, html)
            {:ok, html}

          other ->
            other
        end
    end
  end

  @doc "How many entries the cache holds and the bytes of their HTML."
  def size(cache \\ __MODULE__) do
    %{entries: :ets.info(cache, :size) - 2, bytes: :ets.lookup_element(cache, :bytes, 2)}
  end

  @doc "Empties the cache."
  def clear(cache \\ __MODULE__), do: GenServer.call(cache, :clear)

  # An entry is `{key, html, bytes, read}`: `read` is when it was last
  # asked for. The table has two more rows, `{:bytes, total}` and `{:max,
  # max_bytes}`, whose keys are atoms and so can never be an entry's.
  defp lookup(cache, key) do
    case :ets.lookup(cache, key) do
      [{^key, html, _bytes, _read}] ->
        :ets.update_element(cache, key, {4, System.monotonic_time()})
        {:ok, html}

      [] ->
        :miss
    end
  rescue
    # No table: the cache is not running.
    ArgumentError -> :miss
  end

  defp keep(cache, key, html) do
    bytes = byte_size(html)
    max = :ets.lookup_element(cache, :max, 2)

    if bytes <= div(max, 8) and
         :ets.insert_new(cache, {key, html, bytes, System.monotonic_time()}) do
      if :ets.update_counter(cache, :bytes, bytes) > max, do: GenServer.cast(cache, :trim)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :name, __MODULE__)
    max = Keyword.get(opts, :max_bytes, @default_max_bytes)
    :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(table, [{:bytes, 0}, {:max, max}])
    {:ok, %{table: table, max: max}}
  end

  @impl true
  def handle_call(:clear, _from, %{table: table, max: max} = state) do
    :ets.delete_all_objects(table)
    :ets.insert(table, [{:bytes, 0}, {:max, max}])
    {:reply, :ok, state}
  end

  # Drops the entries read longest ago until a quarter of the room is
  # free. Readers go on reading meanwhile: one that asks for an entry as it
  # goes renders it again.
  @impl true
  def handle_cast(:trim, %{table: table, max: max} = state) do
    if :ets.lookup_element(table, :bytes, 2) > max do
      table
      |> :ets.select([{{:"$1", :_, :_, :"$2"}, [{:is_binary, :"$1"}], [{{:"$2", :"$1"}}]}])
      |> Enum.sort()
      |> Enum.reduce_while(nil, fn {_read, key}, _acc ->
        if :ets.lookup_element(table, :bytes, 2) <= div(max * 3, 4) do
          {:halt, nil}
        else
          for {_key, _html, bytes, _read} <- :ets.take(table, key),
              do: :ets.update_counter(table, :bytes, -bytes)

          {:cont, nil}
        end
      end)
    end

    {:noreply, state}
  end
end
