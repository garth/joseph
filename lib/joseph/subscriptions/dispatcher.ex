defmodule Joseph.Subscriptions.Dispatcher do
  @moduledoc """
  Takes the messages the broker sends (`Joseph.Subscriptions.Connection`)
  and does what the subscriptions they match say: for now, notifies the
  user's devices (`action: notify`).

  It keeps the subscriptions in use, from the store, and the topic
  filters they need, which it tells whoever `watch/1`es it whenever they
  change. A subscription is in use when it is not paused and every one
  of its filters is within the topics the server's configuration allows
  (`:subscriptions`, `:topics`); one that is not is logged once, for
  each version of its file.

  For each message:

    * one larger than #{div(64 * 1024, 1024)} KB is dropped;
    * it is read by the subscription's `format` into a notification with
      a group and a state (`Joseph.Subscriptions.NUT`). A state the user
      was last told for that group is dropped, so a repeated event is
      told once. A state marked `lasting`, such as a battery to replace,
      is told again when it was last told a week ago or more; no other
      state ever is;
    * a subscription may send at most its `rate` an hour, and never more
      than the server's ceiling (`:subscriptions`, `:max_rate`), which a
      file cannot raise. All of them together may send at most
      `:total_rate` an hour, so that many files on one topic cannot
      flood the devices either. Beyond either, the newest of each group
      waits, and when the hour allows, those still different from what
      the user was last told are sent, oldest group first. Each
      subscription has a timer of its own for that.

  What the user was last told is kept in the database
  (`Joseph.Subscriptions.Told`), so that a message the broker sends
  again (its retained copy, sent at every subscribe, or one replayed
  after a reconnect or a restart of the server) tells nothing when it
  says what the user already knows. The client cannot tell a retained
  message from a new one (`tortoise311` does not say), and does not
  need to. What waits for the rate is kept there too
  (`Joseph.Subscriptions.Held`) and sent after a restart. The count of
  what was sent in the hour is kept in memory only, so a restart of the
  server lets the hour start again.

  The notification goes to `Joseph.Push.notify/2` in a task of its own,
  with the tag `subscription/<id>/<group>`, so that a newer state
  replaces an older one on a device, and the category `alert`. No part
  of a message reaches an agent, and the payload is never logged.

  Options: `:name`; `:store`, the subscriptions' store; `:topic`, the
  store's PubSub topic; `:allowed`, the allowed filters; `:max_rate` and
  `:total_rate` (from the configuration by default); `:notify`, a
  function given each notification (tests); `:release`, `false` to leave
  sending what waited to `release/2` (tests); `:window`, the length of
  the rate's hour in milliseconds (tests).
  """

  use GenServer

  require Logger

  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions
  alias Joseph.Subscriptions.{Held, NUT, Told, Topic}

  @max_payload 64 * 1024
  @remind_after 7 * 24 * 3600

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Hands over a message: `%{topic:, payload:}`. `at` is when it
  arrived.
  """
  def deliver(server \\ __MODULE__, message, at \\ DateTime.utc_now()) do
    GenServer.cast(server, {:deliver, message, at})
  end

  @doc "The topic filters the subscriptions in use need, sorted."
  def filters(server \\ __MODULE__), do: GenServer.call(server, :filters)

  @doc """
  Sends the caller `{:subscription_filters, filters}` whenever the
  filters change, until it stops.
  """
  def watch(server \\ __MODULE__), do: GenServer.call(server, {:watch, self()})

  @doc "Sends what waited for the rate, as it stands at `at`, for every subscription."
  def release(server \\ __MODULE__, at), do: GenServer.call(server, {:release, at})

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, Joseph.Subscriptions.Store)
    topic = Keyword.get(opts, :topic, Joseph.Subscriptions.topic())
    Phoenix.PubSub.subscribe(Joseph.PubSub, topic)

    state =
      %{
        store: store,
        allowed: Keyword.get_lazy(opts, :allowed, &Subscriptions.allowed/0),
        max_rate: Keyword.get_lazy(opts, :max_rate, &Subscriptions.max_rate/0),
        total_rate: Keyword.get_lazy(opts, :total_rate, &Subscriptions.total_rate/0),
        notify: Keyword.get(opts, :notify, &push/1),
        release: Keyword.get(opts, :release, true),
        window: Keyword.get(opts, :window, :timer.hours(1)),
        subscriptions: [],
        filters: [],
        refused: MapSet.new(),
        capped: MapSet.new(),
        watchers: %{},
        # id => [at]: when each notification was sent, newest first.
        sent: %{},
        # [at]: the same for all of them together.
        all_sent: [],
        # id => %{group => {note, at}}: waiting for the rate.
        held: %{},
        # id => timer: when to look at what waits again.
        timers: %{}
      }
      |> refresh()
      |> load_held()

    {:ok, state}
  end

  @impl true
  def handle_call(:filters, _from, state), do: {:reply, state.filters, state}

  def handle_call({:watch, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, put_in(state.watchers[ref], pid)}
  end

  def handle_call({:release, at}, _from, state) do
    state = Enum.reduce(state.subscriptions, state, &release_held(&2, &1, at))
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:deliver, message, at}, state), do: {:noreply, handle(state, message, at)}

  @impl true
  def handle_info({:subscriptions_changed, _changes}, state), do: {:noreply, refresh(state)}

  def handle_info({:release, id}, state) do
    state = %{state | timers: Map.delete(state.timers, id)}

    case Enum.find(state.subscriptions, &(&1.id == id)) do
      nil -> {:noreply, state}
      sub -> {:noreply, release_held(state, sub, DateTime.utc_now())}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | watchers: Map.delete(state.watchers, ref)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The subscriptions in use, and the filters they need.
  defp refresh(state) do
    all = Store.list(state.store)

    {in_use, refused} =
      all
      |> Enum.reject(& &1.paused)
      |> Enum.split_with(fn sub -> Enum.all?(sub.topics, &Topic.within?(&1, state.allowed)) end)

    for sub <- refused, not MapSet.member?(state.refused, {sub.id, sub.version}) do
      Logger.warning(
        "Subscription #{sub.id} is not in use: its topics are not all among those " <>
          "the server's configuration allows (#{Enum.join(state.allowed, ", ")})"
      )
    end

    capped = for sub <- in_use, sub.rate > state.max_rate, into: MapSet.new(), do: sub_key(sub)

    for sub <- in_use,
        sub.rate > state.max_rate,
        not MapSet.member?(state.capped, sub_key(sub)) do
      Logger.warning(
        "Subscription #{sub.id} asks for #{sub.rate}/h; the server allows at most " <>
          "#{state.max_rate}/h"
      )
    end

    refused = MapSet.new(refused, &sub_key/1)
    filters = in_use |> Enum.flat_map(& &1.topics) |> Enum.uniq() |> Enum.sort()
    ids = MapSet.new(in_use, & &1.id)

    if filters != state.filters do
      for {_ref, pid} <- state.watchers, do: send(pid, {:subscription_filters, filters})
    end

    {kept, gone} = Map.split_with(state.held, fn {id, _} -> MapSet.member?(ids, id) end)

    for {id, _groups} <- gone,
        do: safely("forget what waits for #{id}", fn -> Held.delete_all(id) end)

    {timers, stale} = Map.split_with(state.timers, fn {id, _} -> MapSet.member?(ids, id) end)
    for {_id, timer} <- stale, do: Process.cancel_timer(timer)

    %{
      state
      | subscriptions: in_use,
        filters: filters,
        refused: refused,
        capped: capped,
        held: kept,
        timers: timers
    }
  end

  defp sub_key(sub), do: {sub.id, sub.version}

  # What waited when the server stopped. What belongs to a subscription
  # no longer in use is forgotten.
  defp load_held(state) do
    ids = MapSet.new(state.subscriptions, & &1.id)
    rows = safely("read what waits for the rate", &Held.list/0) || []

    {rows, gone} = Enum.split_with(rows, fn {id, _note, _at} -> MapSet.member?(ids, id) end)

    for id <- gone |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        do: safely("forget what waits for #{id}", fn -> Held.delete_all(id) end)

    held =
      Enum.reduce(rows, %{}, fn {id, note, at}, held ->
        Map.update(held, id, %{note.group => {note, at}}, &Map.put(&1, note.group, {note, at}))
      end)

    state = %{state | held: held}
    now = DateTime.utc_now()

    state.subscriptions
    |> Enum.filter(&Map.has_key?(held, &1.id))
    |> Enum.reduce(state, &schedule(&2, &1, now))
  end

  defp handle(state, %{topic: topic, payload: payload}, at) do
    if byte_size(payload) > @max_payload do
      Logger.warning("Dropped a message on #{topic}: it is larger than 64 KB")
      state
    else
      state.subscriptions
      |> Enum.filter(fn sub -> Enum.any?(sub.topics, &Topic.match?(&1, topic)) end)
      |> Enum.reduce(state, &notify(&2, &1, payload, at))
    end
  end

  defp notify(state, %{action: "notify"} = sub, payload, at) do
    case read(sub.format, payload) do
      {:ok, note} ->
        groups = Map.get(state.held, sub.id, %{})

        cond do
          # The newest state takes the place of the one waiting, which
          # keeps its place in the queue.
          Map.has_key?(groups, note.group) ->
            {older, held_at} = groups[note.group]
            if older.state != note.state, do: persist_held(sub, note, held_at)
            hold(state, sub, Map.put(groups, note.group, {note, held_at}))

          told?(sub, note, at) ->
            state

          room?(state, sub, at) ->
            send_note(state, sub, note, at)

          true ->
            persist_held(sub, note, at)

            state
            |> hold(sub, Map.put(groups, note.group, {note, at}))
            |> schedule(sub, at)
        end

      :error ->
        Logger.warning("Subscription #{sub.id}: a message could not be read as #{sub.format}")
        state
    end
  end

  defp hold(state, sub, groups) when groups == %{},
    do: %{state | held: Map.delete(state.held, sub.id)}

  defp hold(state, sub, groups), do: %{state | held: Map.put(state.held, sub.id, groups)}

  defp persist_held(sub, note, at) do
    safely("record what waits for #{sub.id}", fn -> Held.put(sub.id, note, at) end)
  end

  defp read("nut", payload), do: NUT.notification(payload)

  # Whether the user was last told this state. Only a lasting state is
  # told again, a week on. When the database cannot answer, the state
  # counts as not told: a notification twice is better than none.
  defp told?(sub, note, at) do
    case safely("read what was told for #{sub.id}", fn -> Told.get(sub.id, note.group) end) do
      %Told{state: state, told_at: told_at} when state == note.state ->
        not note.lasting or DateTime.diff(at, told_at) < @remind_after

      _ ->
        false
    end
  end

  defp rate(state, sub), do: min(sub.rate, state.max_rate)

  defp recent(state, times, at) do
    Enum.filter(times, &(DateTime.diff(at, &1, :millisecond) < state.window))
  end

  defp sub_recent(state, sub, at), do: recent(state, Map.get(state.sent, sub.id, []), at)

  defp room?(state, sub, at) do
    length(sub_recent(state, sub, at)) < rate(state, sub) and
      length(recent(state, state.all_sent, at)) < state.total_rate
  end

  # What the user is told is stored first, so that a crash in between
  # loses a notification rather than sending one twice. When it cannot
  # be stored, the notification is sent all the same.
  defp send_note(state, sub, note, at) do
    safely("record what was told for #{sub.id}", fn ->
      Told.put(sub.id, note.group, note.state, at)
    end)

    state.notify.(%{
      title: note.title,
      body: note.body,
      url: "/",
      tag: "subscription/#{sub.id}/#{note.group}",
      category: "alert"
    })

    %{
      state
      | sent: Map.put(state.sent, sub.id, [at | sub_recent(state, sub, at)]),
        all_sent: [at | recent(state, state.all_sent, at)]
    }
  end

  defp release_held(state, sub, at) do
    groups = Map.get(state.held, sub.id, %{})

    {state, left} =
      groups
      |> Enum.sort_by(fn {_group, {_note, held_at}} ->
        DateTime.to_unix(held_at, :microsecond)
      end)
      |> Enum.reduce({state, %{}}, fn {group, {note, held_at}}, {state, left} ->
        cond do
          told?(sub, note, at) ->
            unhold(sub, group)
            {state, left}

          room?(state, sub, at) ->
            state = send_note(state, sub, note, at)
            unhold(sub, group)
            {state, left}

          true ->
            {state, Map.put(left, group, {note, held_at})}
        end
      end)

    state = hold(state, sub, left)
    if left == %{}, do: state, else: schedule(state, sub, at)
  end

  defp unhold(sub, group) do
    safely("forget what waited for #{sub.id}", fn -> Held.delete(sub.id, group) end)
  end

  # Wakes, for this subscription alone, when both its own count and the
  # count of all of them leave room.
  defp schedule(%{release: false} = state, _sub, _at), do: state

  defp schedule(state, sub, at) do
    wake =
      Enum.max(
        [
          free_at(state, sub_recent(state, sub, at), rate(state, sub), at),
          free_at(state, recent(state, state.all_sent, at), state.total_rate, at)
        ],
        DateTime
      )

    case state.timers[sub.id] do
      nil -> :ok
      timer -> Process.cancel_timer(timer)
    end

    wait = max(DateTime.diff(wake, at, :millisecond), 0) + 5
    timer = Process.send_after(self(), {:release, sub.id}, wait)
    %{state | timers: Map.put(state.timers, sub.id, timer)}
  end

  # When a count of `times` (newest first, all within the window) drops
  # below `limit`.
  defp free_at(state, times, limit, at) do
    case Enum.at(times, limit - 1) do
      nil -> at
      oldest -> DateTime.add(oldest, state.window, :millisecond)
    end
  end

  defp safely(what, fun) do
    fun.()
  rescue
    # Only the error's kind: its message could hold what was written.
    error ->
      Logger.warning("Subscriptions could not #{what} (#{inspect(error.__struct__)})")
      nil
  end

  defp push(notification) do
    Task.start(fn -> Joseph.Push.notify(notification) end)
  end
end
