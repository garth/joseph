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
      was last told for that group less than a week ago is dropped, so a
      repeated event is told once, and one that persists, such as a
      battery to replace, once a week;
    * a subscription may send at most its `rate` an hour. Beyond that
      the newest of each group waits, and when the hour allows, those
      still different from what the user was last told are sent, oldest
      group first.

  What the user was last told is kept in the database
  (`Joseph.Subscriptions.Told`), so that a message the broker sends
  again (its retained copy, sent at every subscribe, or one replayed
  after a reconnect or a restart of the server) tells nothing when it
  says what the user already knows. The client cannot tell a retained
  message from a new one (`tortoise311` does not say), and does not
  need to. The rate's count and what waits for it are kept in memory.

  The notification goes to `Joseph.Push.notify/2` in a task of its own,
  with the tag `subscription/<id>/<group>`, so that a newer state
  replaces an older one on a device, and the category `alert`. No part
  of a message reaches an agent, and the payload is never logged.

  Options: `:name`; `:store`, the subscriptions' store; `:topic`, the
  store's PubSub topic; `:allowed`, the allowed filters; `:notify`, a
  function given each notification (tests); `:release`, `false` to leave
  sending what waited to `release/2` (tests).
  """

  use GenServer

  require Logger

  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions.{NUT, Told, Topic}

  @max_payload 64 * 1024
  @hour 3600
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

  @doc "Sends what waited for the rate, as it stands at `at`."
  def release(server \\ __MODULE__, at), do: GenServer.call(server, {:release, at})

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, Joseph.Subscriptions.Store)
    topic = Keyword.get(opts, :topic, Joseph.Subscriptions.topic())
    Phoenix.PubSub.subscribe(Joseph.PubSub, topic)

    state =
      %{
        store: store,
        allowed: Keyword.get_lazy(opts, :allowed, &Joseph.Subscriptions.allowed/0),
        notify: Keyword.get(opts, :notify, &push/1),
        release: Keyword.get(opts, :release, true),
        subscriptions: [],
        filters: [],
        refused: MapSet.new(),
        watchers: %{},
        # id => [at]: when each notification was sent, newest first.
        sent: %{},
        # id => %{group => {note, at}}: waiting for the rate.
        held: %{},
        timer: nil
      }
      |> refresh()

    {:ok, state}
  end

  @impl true
  def handle_call(:filters, _from, state), do: {:reply, state.filters, state}

  def handle_call({:watch, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, put_in(state.watchers[ref], pid)}
  end

  def handle_call({:release, at}, _from, state), do: {:reply, :ok, release_held(state, at)}

  @impl true
  def handle_cast({:deliver, message, at}, state), do: {:noreply, handle(state, message, at)}

  @impl true
  def handle_info({:subscriptions_changed, _changes}, state), do: {:noreply, refresh(state)}

  def handle_info(:release, state) do
    {:noreply, release_held(%{state | timer: nil}, DateTime.utc_now())}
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

    refused = MapSet.new(refused, &{&1.id, &1.version})
    filters = in_use |> Enum.flat_map(& &1.topics) |> Enum.uniq() |> Enum.sort()
    ids = MapSet.new(in_use, & &1.id)

    if filters != state.filters do
      for {_ref, pid} <- state.watchers, do: send(pid, {:subscription_filters, filters})
    end

    %{
      state
      | subscriptions: in_use,
        filters: filters,
        refused: refused,
        held: Map.filter(state.held, fn {id, _} -> MapSet.member?(ids, id) end)
    }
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
            {_older, held_at} = groups[note.group]
            hold(state, sub, Map.put(groups, note.group, {note, held_at}))

          told?(state, {sub.id, note.group}, note.state, at) ->
            state

          room?(state, sub, at) ->
            send_note(state, sub, note, at)

          true ->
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

  defp read("nut", payload), do: NUT.notification(payload)

  defp told?(_state, {id, group}, value, at) do
    case Told.get(id, group) do
      %Told{state: ^value, told_at: told_at} -> DateTime.diff(at, told_at) < @remind_after
      _ -> false
    end
  end

  defp recent(state, sub, at) do
    state.sent |> Map.get(sub.id, []) |> Enum.filter(&(DateTime.diff(at, &1) < @hour))
  end

  defp room?(state, sub, at), do: length(recent(state, sub, at)) < sub.rate

  # What the user is told is stored first, so that a crash in between
  # loses a notification rather than sending one twice.
  defp send_note(state, sub, note, at) do
    Told.put(sub.id, note.group, note.state, at)

    state.notify.(%{
      title: note.title,
      body: note.body,
      url: "/",
      tag: "subscription/#{sub.id}/#{note.group}",
      category: "alert"
    })

    put_in(state, [:sent, sub.id], [at | recent(state, sub, at)])
  end

  defp release_held(state, at) do
    Enum.reduce(state.subscriptions, state, fn sub, state ->
      groups = Map.get(state.held, sub.id, %{})

      {state, left} =
        groups
        |> Enum.sort_by(fn {_group, {_note, held_at}} ->
          DateTime.to_unix(held_at, :microsecond)
        end)
        |> Enum.reduce({state, %{}}, fn {group, {note, held_at}}, {state, left} ->
          cond do
            told?(state, {sub.id, group}, note.state, at) -> {state, left}
            room?(state, sub, at) -> {send_note(state, sub, note, at), left}
            true -> {state, Map.put(left, group, {note, held_at})}
          end
        end)

      state = hold(state, sub, left)
      if left == %{}, do: state, else: schedule(state, sub, at)
    end)
  end

  # Wakes when the oldest notification sent in the hour leaves it.
  defp schedule(%{release: false} = state, _sub, _at), do: state
  defp schedule(%{timer: timer} = state, _sub, _at) when timer != nil, do: state

  defp schedule(state, sub, at) do
    wait =
      case state |> recent(sub, at) |> List.last() do
        nil -> 0
        oldest -> max(@hour - DateTime.diff(at, oldest), 0)
      end

    %{state | timer: Process.send_after(self(), :release, :timer.seconds(wait + 1))}
  end

  defp push(notification) do
    Task.start(fn -> Joseph.Push.notify(notification) end)
  end
end
