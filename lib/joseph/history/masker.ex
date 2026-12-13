defmodule Joseph.History.Masker do
  @moduledoc """
  Makes the masked copies of the events of Joseph's conversations
  (`Joseph.History.Masks`) as they are written.

  It hears every session's events (`Joseph.Sessions.subscribe_all/0`),
  and masks each one of Joseph's sessions of a type that gets a copy as
  soon as it is committed, in this process: never inside the session's
  own transaction, so that scanning holds no lock and a fault in it
  cannot reach the session. Each string is scanned in a process of its
  own with a deadline (`Joseph.Secrets`).

  At start, and then every `:sweep_every` (an hour), it sweeps for events
  with no copy of the current version, newest conversation first, one
  batch at a time so that new events are masked between batches. That
  fills in the history at the first boot after an upgrade, masks it again
  after the rules change, and catches anything missed while it was down.

  Tests leave it off (`config :joseph, :history_masker, false`, which
  `enabled: true` overrides) and call `Joseph.History.Masks.sweep/1`;
  `sync/1` waits for it to catch up.
  """

  use GenServer

  require Logger

  alias Joseph.History.Masks
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}

  @batch 200

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Returns once the masker has handled every event sent to it before the
  call, and finished a sweep it was in the middle of.
  """
  def sync(timeout \\ 30_000), do: GenServer.call(__MODULE__, :sync, timeout)

  @impl true
  def init(opts) do
    config = Application.get_env(:joseph, :history_masker, [])

    case Keyword.get(opts, :enabled, config != false) do
      false ->
        :ignore

      true ->
        :ok = Sessions.subscribe_all()
        send(self(), :sweep)
        opts = Keyword.merge(if(config == false, do: [], else: config), opts)

        {:ok,
         %{
           every: Keyword.get(opts, :sweep_every, :timer.hours(1)),
           cursor: nil,
           kinds: %{},
           waiting: []
         }}
    end
  end

  @impl true
  def handle_info({:session_event, %Event{} = event}, state) do
    if Masks.maskable?(event) do
      {kind, state} = kind(event.session_id, state)
      if kind == "coordinator", do: guarded(fn -> Masks.put([event]) end)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info(:sweep, %{cursor: nil} = state) do
    send(self(), :step)
    {:noreply, %{state | cursor: guarded(&Masks.cursor/0, %{sessions: [], below: nil})}}
  end

  def handle_info(:sweep, state), do: {:noreply, state}

  def handle_info(:step, %{cursor: cursor} = state) when cursor != nil do
    case guarded(fn -> Masks.step(cursor, @batch) end, :done) do
      {:more, cursor, _count} ->
        send(self(), :step)
        {:noreply, %{state | cursor: cursor}}

      :done ->
        if state.every, do: Process.send_after(self(), :sweep, state.every)
        Enum.each(state.waiting, &GenServer.reply(&1, :ok))
        {:noreply, %{state | cursor: nil, waiting: []}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:sync, _from, %{cursor: nil} = state), do: {:reply, :ok, state}
  def handle_call(:sync, from, state), do: {:noreply, %{state | waiting: [from | state.waiting]}}

  # The kind of a session, read once and kept: a session's kind never
  # changes.
  defp kind(session_id, state) do
    case state.kinds do
      %{^session_id => kind} ->
        {kind, state}

      _ ->
        kind = guarded(fn -> Repo.get(Session, session_id) end, nil)
        kind = kind && kind.kind
        {kind, if(kind, do: put_in(state.kinds[session_id], kind), else: state)}
    end
  end

  # A database that is busy or gone for a moment loses nothing: the next
  # sweep masks whatever was missed.
  defp guarded(fun, fallback \\ nil) do
    fun.()
  rescue
    exception ->
      Logger.warning("Masking the history failed: #{inspect(exception.__struct__)}")
      fallback
  end
end
