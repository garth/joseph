defmodule Joseph.Subscriptions.Dispatcher do
  @moduledoc """
  Takes the messages the broker sends (`Joseph.Subscriptions.Connection`)
  and does what the subscriptions they match say: notifies the user's
  devices (`action: notify`), or hands the message to
  `Joseph.Subscriptions.Starter`, which starts a task
  (`action: new-session`). What follows the size limit below is about
  notifications.

  It keeps the subscriptions in use, from the store, and the topic
  filters they need, which it tells whoever `watch/1`es it whenever they
  change. A subscription is in use when it is not paused and every one
  of its filters is within the topics the server's configuration allows
  (`:subscriptions`, `:topics`); one that is not is logged once, for
  each version of its file.

  For each message:

    * one that is not text, or larger than #{div(64 * 1024, 1024)} KB, is
      dropped;
    * it is read by the subscription's `format` into a notification with
      a group and a state (`Joseph.Subscriptions.NUT`). Each topic a
      subscription matches has groups of its own, so that two UPSes on
      one filter never hide each other's news; a subscription follows at
      most #{16} topics, and drops (and logs) a message on any other. A
      state the user was last told for that topic and group is dropped,
      however long ago it was told, so a repeated event, or one the
      broker sends again, is told once;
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
  (`Joseph.Subscriptions.Held`) and sent after a restart, and so is what
  was sent (`Joseph.Subscriptions.Sent`), whose times are the hour's
  count after a restart.

  A notification is written to the database with what the user is told,
  in one transaction, before any device is given it; then the Android
  apps' outbox is written at once, here, and the browsers are given it
  by `Joseph.Subscriptions.Courier`. Both go in the order the
  notifications were written, and what a restart interrupted is given
  out after it. When the database cannot answer, nothing is sent: the
  notification waits in memory and is tried again after `:retry_after`.

  The tag is `subscription/<id>/<topic>/<group>`, the topic as a short
  hash, so that a newer state replaces an older one on a device, and
  the category is `alert`. No part of a message reaches an agent, and
  the payload is never logged.

  Options: `:name`; `:store`, the subscriptions' store; `:topic`, the
  store's PubSub topic; `:allowed`, the allowed filters; `:max_rate` and
  `:total_rate` (from the configuration by default); `:notify`, the
  function that writes a notification to the apps' outbox, which raises
  when it cannot (tests give their own); `:starter`, the
  `Joseph.Subscriptions.Starter`; `:courier`, the
  `Joseph.Subscriptions.Courier` to wake, or `nil`; `:release`, `false`
  to leave sending what waited, and trying again, to `release/2`
  (tests); `:window`, the length of the rate's hour in milliseconds
  (tests); `:retry_after`, in milliseconds (30 s).
  """

  use GenServer

  require Logger

  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions
  alias Joseph.Subscriptions.{Courier, Held, NUT, Sent, Starter, Told, Topic}

  @max_payload 64 * 1024
  @max_topics 16

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The largest payload read, in bytes."
  def max_payload, do: @max_payload

  @doc """
  Hands over a message: `%{topic:, payload:}`, with `after_subscribe:
  true` when it came right after a subscribe
  (`Joseph.Subscriptions.Handler`). `at` is when it arrived.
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

  @doc """
  Does now, as it stands at `at`, what the timers do: reads again what
  could not be read, gives the apps what they were not given, and sends
  what waited for the rate, for every subscription.
  """
  def release(server \\ __MODULE__, at), do: GenServer.call(server, {:release, at})

  @doc "The tag of the notifications of `subscription_id` from `topic` in `group`."
  def tag(subscription_id, topic, group) do
    hash = :crypto.hash(:sha256, topic) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    "subscription/#{subscription_id}/#{hash}/#{group}"
  end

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
        notify: Keyword.get(opts, :notify, &Joseph.Phone.Outbox.notify/1),
        courier: Keyword.get(opts, :courier, Courier),
        starter: Keyword.get(opts, :starter, Starter),
        release: Keyword.get(opts, :release, true),
        window: Keyword.get(opts, :window, :timer.hours(1)),
        retry_after: Keyword.get(opts, :retry_after, 30_000),
        subscriptions: [],
        filters: [],
        refused: MapSet.new(),
        capped: MapSet.new(),
        # IDs whose files the store could not read or found wrong: what
        # waits for them is kept until the file is mended or goes.
        broken: MapSet.new(),
        watchers: %{},
        # id => [at]: when each notification was sent, newest first.
        sent: %{},
        # [at]: the same for all of them together.
        all_sent: [],
        # id => %{{topic, group} => {note, at}}: waiting for the rate.
        held: %{},
        # id => MapSet of topics it has told or holds something for.
        topics: %{},
        # {id, topic}: topics over the limit, logged once.
        dropped: MapSet.new(),
        # id => timer: when to look at what waits again.
        timers: %{},
        # What could not be read at start and is to be read again.
        unread: MapSet.new([:held, :sent, :topics]),
        # Whether the apps may have rows not yet given to them.
        apps: true,
        retry: nil
      }
      |> refresh()
      |> retry(DateTime.utc_now(), :schedule)

    {:ok, state}
  end

  @impl true
  def handle_call(:filters, _from, state), do: {:reply, state.filters, state}

  def handle_call({:watch, pid}, _from, state) do
    ref = Process.monitor(pid)
    {:reply, :ok, put_in(state.watchers[ref], pid)}
  end

  def handle_call({:release, at}, _from, state), do: {:reply, :ok, retry(state, at, :release)}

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

  def handle_info(:retry, state),
    do: {:noreply, retry(%{state | retry: nil}, DateTime.utc_now(), :release)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | watchers: Map.delete(state.watchers, ref)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Reads what could not be read, gives the apps what they were not
  # given, and sends what waits wherever the hour has room (`:release`),
  # or sets the timers for it (`:schedule`, at start).
  defp retry(state, at, how) do
    state =
      state
      |> load(:sent)
      |> load(:topics)
      |> load(:held)
      |> forget_unused()
      |> give_apps()

    state =
      state.subscriptions
      |> Enum.filter(&Map.has_key?(state.held, &1.id))
      |> Enum.reduce(state, fn sub, state ->
        if how == :release, do: release_held(state, sub, at), else: schedule(state, sub, at)
      end)

    if state.unread == MapSet.new() and not state.apps, do: state, else: try_later(state)
  end

  defp try_later(%{release: false} = state), do: state
  defp try_later(%{retry: timer} = state) when timer != nil, do: state

  defp try_later(state) do
    %{state | retry: Process.send_after(self(), :retry, state.retry_after)}
  end

  # The hour's count, from what was sent before a restart.
  defp load(state, :sent) do
    if MapSet.member?(state.unread, :sent) do
      case attempt("read what was sent", &Sent.times/0) do
        {:ok, times} ->
          all = times |> Map.values() |> List.flatten() |> Enum.sort({:desc, DateTime})
          sent = Map.merge(times, state.sent, fn _id, old, new -> new ++ old end)

          %{
            state
            | sent: sent,
              all_sent: Enum.sort(state.all_sent ++ all, {:desc, DateTime}),
              unread: MapSet.delete(state.unread, :sent)
          }

        :error ->
          state
      end
    else
      state
    end
  end

  defp load(state, :topics) do
    if MapSet.member?(state.unread, :topics) do
      case attempt("read the topics told", &Told.topics/0) do
        {:ok, pairs} ->
          topics =
            Enum.reduce(pairs, state.topics, fn {id, topic}, topics ->
              Map.update(topics, id, MapSet.new([topic]), &MapSet.put(&1, topic))
            end)

          %{state | topics: topics, unread: MapSet.delete(state.unread, :topics)}

        :error ->
          state
      end
    else
      state
    end
  end

  # What waited when the server stopped, for the subscriptions in use.
  # What came in since, in memory, takes the place of a stored copy.
  defp load(state, :held) do
    if MapSet.member?(state.unread, :held) do
      case attempt("read what waits for the rate", &Held.list/0) do
        {:ok, rows} ->
          merge_held(%{state | unread: MapSet.delete(state.unread, :held)}, rows)

        :error ->
          state
      end
    else
      state
    end
  end

  defp merge_held(state, rows) do
    ids = in_use(state)

    Enum.reduce(rows, state, fn {id, topic, note, at}, state ->
      if MapSet.member?(ids, id) and covers?(state, id, topic) do
        groups = Map.get(state.held, id, %{})
        groups = Map.put_new(groups, {topic, note.group}, {note, at})

        %{state | held: Map.put(state.held, id, groups)}
        |> track(id, topic)
      else
        state
      end
    end)
  end

  defp in_use(state), do: MapSet.new(state.subscriptions, & &1.id)

  defp covers?(state, id, topic) do
    case Enum.find(state.subscriptions, &(&1.id == id)) do
      nil -> false
      sub -> Enum.any?(sub.topics, &Topic.match?(&1, topic))
    end
  end

  # The subscriptions in use, and the filters they need.
  defp refresh(state) do
    all = Store.list(state.store)
    broken = broken(state.store)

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
    before = in_use(state)
    ids = MapSet.new(in_use, & &1.id)

    if filters != state.filters do
      for {_ref, pid} <- state.watchers, do: send(pid, {:subscription_filters, filters})
    end

    {timers, stale} = Map.split_with(state.timers, fn {id, _} -> MapSet.member?(ids, id) end)
    for {_id, timer} <- stale, do: Process.cancel_timer(timer)

    state = %{
      state
      | subscriptions: in_use,
        filters: filters,
        refused: refused,
        capped: capped,
        broken: broken,
        held: Map.take(state.held, MapSet.to_list(ids)),
        timers: timers
    }

    # A subscription back in use (its file mended, say) has what waited
    # for it read again.
    if MapSet.subset?(ids, before) or MapSet.member?(state.unread, :held) do
      state |> drop_moved() |> forget_unused()
    else
      state = %{state | unread: MapSet.put(state.unread, :held)}
      state |> drop_moved() |> load(:held) |> forget_unused() |> schedule_held()
    end
  end

  defp schedule_held(state) do
    now = DateTime.utc_now()

    state.subscriptions
    |> Enum.filter(&(Map.has_key?(state.held, &1.id) and not Map.has_key?(state.timers, &1.id)))
    |> Enum.reduce(state, &schedule(&2, &1, now))
  end

  defp broken(store) do
    store
    |> Store.problems()
    |> Map.keys()
    |> MapSet.new(&Path.rootname/1)
  end

  # What waits from a topic a subscription's filters no longer match,
  # its file having changed, is dropped (`forget_unused/1` deletes the
  # rows).
  defp drop_moved(state) do
    Enum.reduce(state.held, state, fn {id, groups}, state ->
      kept = Map.filter(groups, fn {{topic, _}, _} -> covers?(state, id, topic) end)
      hold(state, id, kept)
    end)
  end

  # The stored rows of a subscription no longer in use go, unless its
  # file is only unreadable or wrong for now, and so do those of a topic
  # its filters no longer match. Nothing goes while what is stored could
  # not be read: there is no knowing what it holds.
  defp forget_unused(state) do
    if MapSet.member?(state.unread, :held) do
      state
    else
      case attempt("read what waits for the rate", &Held.list/0) do
        {:ok, rows} ->
          ids = in_use(state)

          for {id, rows} <- Enum.group_by(rows, &elem(&1, 0)) do
            cond do
              MapSet.member?(ids, id) ->
                for {_id, topic, note, _at} <- rows,
                    not covers?(state, id, topic),
                    do:
                      attempt("forget what waits for #{id}", fn ->
                        Held.delete(id, topic, note.group)
                      end)

              MapSet.member?(state.broken, id) ->
                :kept

              true ->
                attempt("forget what waits for #{id}", fn -> Held.delete_all(id) end)
            end
          end

          state

        :error ->
          state
      end
    end
  end

  defp sub_key(sub), do: {sub.id, sub.version}

  defp handle(state, %{topic: topic, payload: payload} = message, at) do
    cond do
      not is_binary(payload) ->
        state

      byte_size(payload) > @max_payload ->
        Logger.warning("Dropped a message on #{topic}: it is larger than 64 KB")
        state

      true ->
        state.subscriptions
        |> Enum.filter(fn sub -> Enum.any?(sub.topics, &Topic.match?(&1, topic)) end)
        |> Enum.reduce(state, fn
          %{action: "new-session"} = sub, state -> start(state, sub, message, at)
          sub, state -> notify(state, sub, topic, payload, at)
        end)
    end
  end

  # An empty payload is how a retained message is cleared, not a reading.
  defp start(state, _sub, %{payload: ""}, _at), do: state

  defp start(state, sub, message, at) do
    message = Map.take(message, [:topic, :payload, :after_subscribe])
    Starter.deliver(state.starter, sub, message, at)
    state
  end

  defp notify(state, %{action: "notify"} = sub, topic, payload, at) do
    with {:ok, note} <- read(sub.format, payload),
         {:ok, state} <- follow(state, sub, topic) do
      groups = Map.get(state.held, sub.id, %{})
      key = {topic, note.group}

      cond do
        # The newest state takes the place of the one waiting, which
        # keeps its place in the queue.
        Map.has_key?(groups, key) ->
          {older, held_at} = groups[key]
          if older.state != note.state, do: persist_held(sub, topic, note, held_at)
          hold(state, sub.id, Map.put(groups, key, {note, held_at}))

        true ->
          case told?(sub, topic, note) do
            true ->
              state

            false ->
              if room?(state, sub, at) do
                case send_note(state, sub, topic, note, at) do
                  {:ok, state} -> state
                  :error -> wait(state, sub, topic, note, at, false)
                end
              else
                wait(state, sub, topic, note, at, true)
              end

            :error ->
              wait(state, sub, topic, note, at, false)
          end
      end
    else
      :error ->
        Logger.warning("Subscription #{sub.id}: a message could not be read as #{sub.format}")
        state

      {:dropped, state} ->
        state
    end
  end

  # Holds `note`: for the rate (`for_rate`), or because the database
  # could not answer, when it is tried again with what else waits.
  defp wait(state, sub, topic, note, at, for_rate) do
    persist_held(sub, topic, note, at)
    groups = state.held |> Map.get(sub.id, %{}) |> Map.put({topic, note.group}, {note, at})
    state = hold(state, sub.id, groups)
    if for_rate, do: schedule(state, sub, at), else: try_later(state)
  end

  # The topics a subscription follows are counted, so that a publisher on
  # a filter with wildcards cannot make it keep an unbounded number of
  # them, in memory and in the database.
  defp follow(state, sub, topic) do
    known = Map.get(state.topics, sub.id, MapSet.new())

    cond do
      MapSet.member?(known, topic) ->
        {:ok, state}

      Enum.count(known, &covers?(state, sub.id, &1)) < @max_topics ->
        {:ok, track(state, sub.id, topic)}

      # Each is logged once, and only the first few: the topics are the
      # publisher's to choose.
      MapSet.member?(state.dropped, {sub.id, topic}) or MapSet.size(state.dropped) >= 64 ->
        {:dropped, state}

      true ->
        Logger.warning(
          "Subscription #{sub.id} already follows #{@max_topics} topics; " <>
            "messages on another, #{topic}, are dropped"
        )

        {:dropped, %{state | dropped: MapSet.put(state.dropped, {sub.id, topic})}}
    end
  end

  defp track(state, id, topic) do
    topics = Map.update(state.topics, id, MapSet.new([topic]), &MapSet.put(&1, topic))
    %{state | topics: topics}
  end

  defp hold(state, id, groups) when groups == %{},
    do: %{state | held: Map.delete(state.held, id)}

  defp hold(state, id, groups), do: %{state | held: Map.put(state.held, id, groups)}

  defp persist_held(sub, topic, note, at) do
    attempt("record what waits for #{sub.id}", fn -> Held.put(sub.id, topic, note, at) end)
  end

  defp read("nut", payload), do: NUT.notification(payload)

  # Whether the user was last told this state, for this topic: `true`,
  # `false`, or `:error` when the database cannot answer.
  defp told?(sub, topic, note) do
    case attempt("read what was told for #{sub.id}", fn ->
           Told.get(sub.id, topic, note.group)
         end) do
      {:ok, %Told{state: state}} -> state == note.state
      {:ok, nil} -> false
      :error -> :error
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

  # What the user is told and the notification are written in one
  # transaction, before any device is given it; when they cannot be,
  # nothing is sent. Then the apps are given it, and the courier is
  # woken for the browsers.
  defp send_note(state, sub, topic, note, at) do
    case Sent.record(sub.id, topic, note, tag(sub.id, topic, note.group), at) do
      {:ok, _sent} ->
        state = %{
          state
          | sent: Map.put(state.sent, sub.id, [at | sub_recent(state, sub, at)]),
            all_sent: [at | recent(state, state.all_sent, at)],
            apps: true
        }

        if state.courier, do: Courier.wake(state.courier)
        {:ok, give_apps(state)}

      {:error, error} ->
        log_error("record a notification for #{sub.id}", error)
        :error
    end
  end

  # Writes to the apps' outbox every notification not yet in it, oldest
  # first, and stops at the first that cannot be written, so that an
  # older state is never written after a newer one with its tag.
  defp give_apps(%{apps: false} = state), do: state

  defp give_apps(state) do
    case attempt("read the notifications for the apps", &Sent.for_apps/0) do
      {:ok, rows} ->
        done =
          Enum.reduce_while(rows, true, fn sent, true ->
            case attempt("give the apps a notification", fn ->
                   state.notify.(Sent.notification(sent))
                   Sent.mark(sent, :apps_at)
                 end) do
              {:ok, _} -> {:cont, true}
              :error -> {:halt, false}
            end
          end)

        if done, do: %{state | apps: false}, else: try_later(state)

      :error ->
        try_later(state)
    end
  end

  defp release_held(state, sub, at) do
    groups = Map.get(state.held, sub.id, %{})

    {state, left} =
      groups
      |> Enum.sort_by(fn {_key, {_note, held_at}} -> DateTime.to_unix(held_at, :microsecond) end)
      |> Enum.reduce({state, %{}}, fn {{topic, group} = key, {note, held_at}}, {state, left} ->
        case told?(sub, topic, note) do
          true ->
            unhold(sub, topic, group)
            {state, left}

          false ->
            if room?(state, sub, at) do
              case send_note(state, sub, topic, note, at) do
                {:ok, state} ->
                  unhold(sub, topic, group)
                  {state, left}

                :error ->
                  {try_later(state), Map.put(left, key, {note, held_at})}
              end
            else
              {state, Map.put(left, key, {note, held_at})}
            end

          :error ->
            {try_later(state), Map.put(left, key, {note, held_at})}
        end
      end)

    state = hold(state, sub.id, left)
    if left == %{}, do: state, else: schedule(state, sub, at)
  end

  defp unhold(sub, topic, group) do
    attempt("forget what waited for #{sub.id}", fn -> Held.delete(sub.id, topic, group) end)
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

  defp attempt(what, fun) do
    {:ok, fun.()}
  rescue
    error ->
      log_error(what, error)
      :error
  end

  # Only the error's kind: its message could hold what was written.
  defp log_error(what, error) when is_exception(error),
    do: Logger.warning("Subscriptions could not #{what} (#{inspect(error.__struct__)})")

  defp log_error(what, _error), do: Logger.warning("Subscriptions could not #{what}")
end
