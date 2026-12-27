defmodule Joseph.Push.Notifier do
  @moduledoc """
  Turns what happens in sessions into notifications for the user.

  Two things are worth interrupting someone for: Joseph has said
  something to them, and an agent is waiting to be allowed to do
  something. Everything else reaches the user through Joseph,
  which is the only voice they hear from.

  A notification is only sent while the user is away: while a page of
  the web app is in use on any device (`JosephWeb.Presence.activity/1`),
  no device is sent anything. The check is made when the event arrives.
  What is held back is kept, and when the last page in use stops being
  used, the user gets one catch-up notification for what they have not
  seen: the messages from Joseph that arrived while no page in use showed
  the conversation, and the permission requests that are still open.
  One item is sent as it would have been; several are summed up in one
  notification that opens the dashboard. A message counts as seen once a
  page in use shows the conversation. What is held back lives in this
  process, so a restart of the server forgets it.

  A notification that no longer matters is taken back where that can be
  done (`Joseph.Push.withdraw/1`, which reaches the Android apps and not
  browsers): one for a permission request when the request is decided or
  expires, those for Joseph's messages, the catch-up among them, when a
  page in use shows the conversation on any device, and a catch-up that
  was only about requests once the last of them is decided.

  What goes to the apps, and what is taken back from them, is written to
  their outbox by this process itself, one after another, so a
  withdrawal never comes before the notification it is for. Only the
  browsers' part, which waits on push services, runs in a task. A push
  service that cannot be reached, or says to come back later, is tried
  again after each of `@retries`, unless the notification no longer
  matters by then: the request was decided, a page in use has shown the
  conversation since, whether or not it is still open, or a newer
  catch-up has gone out, which the older one would replace.

  A third thing is never held back for a page in use: a new device has
  logged in (`Joseph.Auth.subscribe/0`), because the person at a page is
  the one who needs to know when the login was not theirs. It says how
  the device logged in and when, then the name its browser reported
  (`Joseph.Auth.login_line/1`), and opens the settings, where the device
  can be logged out.

  It is not sent the instant the login happens. Logins are gathered for
  `:grace` milliseconds (10 seconds), and for at least `:interval` (a
  minute) after the last such notification, and go out together. The
  wait also lets a browser that has just logged in again claim the push
  subscription its old device record held (`JosephWeb.Auth`), so that it
  is not told of its own login. Both settings are under `config :joseph,
  :login_alert`.

  Each device is told of the logins it was logged in for
  (`Joseph.Auth.there_for?/2`), in one notification that counts them and
  names the first few (`login_alerts/2`). So the new devices of a batch
  are told of those after them, a device logged out since is told of what
  came before that and of nothing after it, and no device is told of its
  own login. The Android apps are told through their outbox, with the
  category `"login"`, which reading the conversation does not take back.
  An app whose device has been logged out is not told: the outbox hands
  nothing to it.

  A device is done with when its app's outbox holds the notification, or
  its push service has taken it or refused it for good. The devices that
  are left are tried again, for a day and with longer waits
  (`@alert_retries`). When every device is done with, or the day is over,
  the login is marked as told of (`alerted_at`) if at least one device
  has the notification. A login that every push service refused, or that
  there was nobody to tell of, is not marked. It is looked for again
  every hour and when the server starts, however long that takes, and so
  is one whose announcement never reached this process. A login found
  that way is not sent to a device whose page has shown it since, and one
  that a day of trying did not bring to anybody is tried once each time.
  A notice can arrive twice, and takes the place of the first by its tag.
  The work is done in a task, and other notifications do not wait for it.

  The pages show the login when they connect, whatever happened to the
  notification, and one that is not marked is shown to a session that
  began after it too (`Joseph.Auth.unseen_logins/1`). That is how a user
  who had to log in again hears of the login before theirs. When their
  browser claims its subscription it takes its old place among the logins
  with it (`Joseph.Push.subscribe/2`), so it is sent the notification as
  well.

  A notification passes through the push service of the user's browser
  and shows on a locked screen, so its text is masked as an agent's copy
  of the history is (`Joseph.Secrets`): a message is masked whole and
  then cut to 300 characters, so that a cut never leaves part of a
  secret the whole would have matched, nor part of a `[redacted]`. A
  message that cannot be checked within `@mask_timeout` goes out as "New
  message from Joseph", never as written. The body of a permission
  request's notification is the server's own words, a label for the tool
  and nothing from the request (`JosephWeb.PermissionView.notice/2`); its
  title names the task, masked.
  """

  use GenServer

  require Logger

  alias Joseph.Auth
  alias Joseph.Auth.Device
  alias Joseph.Push
  alias Joseph.Secrets
  alias Joseph.Sessions
  alias JosephWeb.Presence

  @body_chars 300

  # How long the masking of a message may hold this process up.
  @mask_timeout 2_000

  @generic_body "New message from Joseph"

  # The waits before a push service that could not be reached is tried
  # again.
  @retries [2_000, 10_000, 30_000]

  # Which of the state's `marks` is which.
  @read_mark 1
  @catch_up_mark 2

  # The waits before the devices not told of a login yet are tried again,
  # the last of them repeated for as long as `@alert_for`.
  @alert_retries [2_000, 10_000, 30_000, 120_000, 600_000]
  @alert_for :timer.hours(24)

  # How often logins nobody was told of are looked for, and how soon
  # again when the database did not answer.
  @replay_every :timer.hours(1)
  @replay_retry 5_000

  # How many logins a notification of several names.
  @named_logins 3

  @doc """
  Starts the notifier. `opts[:deliver]` is the function that sends a
  notification, given the notification and the views it can be seen in;
  by default it queues it for the apps (`Joseph.Push.to_apps/2`) and
  sends it to the browsers in a task (`Joseph.Push.to_browsers/2`), with
  `opts[:retries]` for the waits before each further try.
  `opts[:withdraw]` is the function that takes notifications back, given
  `{:tag, tag}` or `{:category, category}`; by default it is
  `Joseph.Push.withdraw/1`. `opts[:prune_every]` is how often what the
  apps' outbox has kept long enough is deleted, an hour unless given, and
  `nil` for never. `opts[:alert]` is the function that tells devices of
  new logins, called in a task for each entry of `login_alerts/2` with
  its notification and its `to`; it returns the `:apps`, `:browsers` and
  `:subscriptions` that are left to try again, which are the next try's
  `to`, with `:told` for whether any device has it, and is
  `Joseph.Push.tell/2` by default. `opts[:replay]`, which
  the application's notifier is started with, has it look at once, and
  then every hour, for logins nobody has been told of
  (`Joseph.Auth.unalerted_logins/1`). `opts[:alert_retries]` is the waits
  before the devices that are left are tried again, the last of them
  repeated, and `opts[:alert_for]` is for how long. `opts[:alert_grace]` and `opts[:alert_interval]`
  override the `:grace` and `:interval` of `config :joseph,
  :login_alert`. `opts[:name]` names the process.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Sessions.subscribe_all()
    Phoenix.PubSub.subscribe(Joseph.PubSub, Presence.topic())
    Auth.subscribe()

    prune_every = Keyword.get(opts, :prune_every, :timer.hours(1))
    if prune_every, do: Process.send_after(self(), :prune, prune_every)

    config = Application.get_env(:joseph, :login_alert, [])

    state = %{
      deliver: Keyword.get(opts, :deliver),
      retries: Keyword.get(opts, :retries, @retries),
      withdraw: Keyword.get(opts, :withdraw, &Push.withdraw/1),
      prune_every: prune_every,
      alert: Keyword.get(opts, :alert, &Push.tell/2),
      alert_retries: Keyword.get(opts, :alert_retries, @alert_retries),
      alert_for: Keyword.get(opts, :alert_for, @alert_for),
      alert_grace: Keyword.get(opts, :alert_grace, Keyword.get(config, :grace, 10_000)),
      alert_interval: Keyword.get(opts, :alert_interval, Keyword.get(config, :interval, 60_000)),
      held: [],
      timer: nil,
      # The requests a catch-up that was only about requests stood for,
      # while any of them is still open. Its notification is taken back
      # when the last is decided.
      catch_up: nil,
      # What the tasks that try a push again read: when a page in use
      # last showed the conversation, and the number of the latest
      # catch-up. They are not sent a message for it, because one may
      # have been asleep for half a minute.
      marks: :atomics.new(2, signed: true) |> tap(&:atomics.put(&1, @read_mark, never())),
      # Whether a notification for a message may still be showing
      # somewhere. Nothing remembers across a restart, so it starts as
      # yes, and the first look at the conversation clears whatever is.
      showing: true,
      # New devices gathered for the next notice; the timer that sends
      # them; when the last notice of a login went.
      logins: [],
      alert_timer: nil,
      alerted_at: nil,
      # Every batch not done with, by its number, which is the order the
      # batches were made in; those ready to be sent, by number; the one
      # being sent now, by the reference of its task, to its number; and
      # the ids of every login that is in a batch, waiting or not.
      batches: %{},
      numbered: 0,
      ready: [],
      sending: %{},
      telling: MapSet.new(),
      # The ids of the logins that were looked for and found, and of
      # those a day of trying brought to nobody.
      found: MapSet.new(),
      given_up: MapSet.new()
    }

    if Keyword.get(opts, :replay, false), do: send(self(), :replay)
    {:ok, state}
  end

  @impl true
  # A permission request was decided or ran out: its notification says
  # nothing true any more.
  def handle_info({:session_event, %{type: type} = event}, state)
      when type in ["permission_answered", "permission_expired"] do
    case get(event, "request") do
      seq when is_integer(seq) ->
        state.withdraw.({:tag, permission_tag(event.session_id, seq)})
        {:noreply, decided(state, {event.session_id, seq})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:session_event, event}, state) do
    case notification(event) do
      nil -> {:noreply, state}
      notification -> {:noreply, decide(%{event: event, notification: notification}, state)}
    end
  end

  # Gathered for a moment and sent, whoever is present: see the
  # moduledoc.
  def handle_info({:device_logged_in, %Device{} = device}, state),
    do: {:noreply, gather(state, [device])}

  def handle_info(:alert, state) do
    now = System.monotonic_time(:millisecond)
    ids = MapSet.new(state.logins, & &1.id)
    {once, logins} = Enum.split_with(state.logins, &(&1.id in state.given_up))

    batches =
      for {logins, once?} <- [{logins, false}, {once, true}], logins != [] do
        %{
          number: nil,
          logins: logins,
          # Planned in the task, the first time.
          alerts: nil,
          found: state.found,
          # The ids of the logins somebody has been told of.
          told: MapSet.new(),
          tries: 0,
          once?: once?,
          planned_again?: false,
          since: now
        }
      end

    state = %{
      state
      | logins: [],
        alert_timer: nil,
        alerted_at: now,
        telling: MapSet.union(state.telling, ids)
    }

    # The older logins first, so that a device told of both batches is
    # told of them in that order.
    batches =
      Enum.sort_by(batches, fn batch -> Enum.min(Enum.map(batch.logins, & &1.login_seq)) end)

    {:noreply, batches |> Enum.reduce(state, &tell(&2, &1)) |> send_next()}
  end

  def handle_info({:tell, number}, state) when is_map_key(state.batches, number),
    do: {:noreply, state |> ready(number) |> send_next()}

  # A batch's task is done, and says which alerts still have devices left
  # and which logins somebody was told of.
  def handle_info({ref, {alerts, told}}, %{sending: sending} = state)
      when is_map_key(sending, ref) do
    Process.demonitor(ref, [:flush])
    {number, sending} = Map.pop!(sending, ref)
    state = %{state | sending: sending}
    batch = Map.fetch!(state.batches, number)
    batch = %{batch | alerts: alerts, told: MapSet.union(batch.told, told)}
    untold = Enum.reject(batch.logins, &(&1.id in batch.told))

    state =
      cond do
        alerts != [] ->
          tell_again(state, batch)

        # The plan is older than the wait, in which a browser that logged
        # in again may have taken its subscription with it. So who can be
        # told is looked up once more before the logins are left for the
        # hour.
        untold != [] and batch.tries > 0 and not batch.planned_again? ->
          tell(state, %{batch | alerts: nil, planned_again?: true})

        mark_alerted(batch) == :ok ->
          done(state, batch)

        true ->
          tell_again(state, batch)
      end

    {:noreply, send_next(state)}
  end

  # The task failed, so nothing is known of what it sent.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{sending: sending} = state)
      when is_map_key(sending, ref) do
    Logger.warning("Telling of new logins failed: #{Joseph.Failure.describe(:exit, reason)}")
    {number, sending} = Map.pop!(sending, ref)
    state = %{state | sending: sending}
    {:noreply, state |> tell_again(Map.fetch!(state.batches, number)) |> send_next()}
  end

  # The logins that nobody has been told of yet, by this run of the server
  # or one before it, gathered as if they had just happened.
  def handle_info(:replay, state) do
    Auth.number_logins()
    logins = Auth.unalerted_logins(Push.reachable())
    Process.send_after(self(), :replay, @replay_every)
    # Those on their way already stay what they are.
    found = for %{id: id} <- logins, id not in known(state), into: state.found, do: id
    {:noreply, gather(%{state | found: found}, logins)}
  rescue
    error -> {:noreply, replay_later(state, Exception.message(error))}
  catch
    :exit, reason -> {:noreply, replay_later(state, Exception.format_exit(reason))}
  end

  # A page came, went or reported on itself.
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, state),
    do: {:noreply, state |> read() |> review()}

  # The last page in use may have run out of its idle window.
  def handle_info(:review, state), do: {:noreply, review(%{state | timer: nil})}

  # What the apps' outbox has kept long enough goes, whether or not
  # anything else is happening.
  def handle_info(:prune, state) do
    Process.send_after(self(), :prune, state.prune_every)

    try do
      Joseph.Phone.Outbox.prune()
    rescue
      error ->
        Logger.warning(
          "The apps' outbox was not pruned: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
        )
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # While a page in use shows the conversation, the user has read what
  # Joseph said, so notifications for its messages are taken back, and
  # those still to be tried again are not.
  defp read(state) do
    with {:active, views, _until} <- Presence.activity(),
         true <- "dashboard" in views do
      :atomics.put(state.marks, @read_mark, System.monotonic_time())
      if state.showing, do: state.withdraw.({:category, "message"})
      %{state | showing: false}
    else
      _ -> state
    end
  end

  # Before any time the clock can give.
  defp never, do: System.monotonic_time() - System.convert_time_unit(1, :second, :native)

  defp sent(state, %{category: "message"}), do: %{state | showing: true}
  defp sent(state, _notification), do: state

  # One of the requests a catch-up stood for has been decided. With the
  # last of them, the catch-up says nothing true any more.
  defp decided(%{catch_up: nil} = state, _request), do: state

  defp decided(state, request) do
    left = MapSet.delete(state.catch_up, request)

    if MapSet.size(left) == 0 do
      state.withdraw.({:tag, "catch-up"})
      %{state | catch_up: nil}
    else
      %{state | catch_up: left}
    end
  end

  defp replay_later(state, why) do
    Logger.warning("Logins not told of before were not looked for: #{why}")
    Process.send_after(self(), :replay, @replay_retry)
    state
  end

  # Adds the logins that are not here already to the next notice.
  defp gather(state, devices) do
    known = known(state)

    case Enum.reject(devices, &(&1.id in known)) do
      [] -> state
      new -> schedule_alert(%{state | logins: new ++ state.logins})
    end
  end

  defp known(state), do: MapSet.union(state.telling, MapSet.new(state.logins, & &1.id))

  # Puts a batch among those ready to be sent, numbering a new one.
  defp tell(state, %{number: nil} = batch) do
    number = state.numbered + 1
    tell(%{state | numbered: number}, %{batch | number: number})
  end

  defp tell(state, batch) do
    %{state | batches: Map.put(state.batches, batch.number, batch)} |> ready(batch.number)
  end

  defp ready(state, number), do: %{state | ready: Enum.sort([number | state.ready])}

  # One batch is sent at a time, the oldest that is ready first, so that
  # two batches never race to the same device. A device that an older
  # batch has yet to reach is left out of a newer one until then (`busy`),
  # so that it is never told of a newer login before an older one.
  defp send_next(%{ready: [number | ready], sending: sending} = state) when sending == %{} do
    state = %{state | ready: ready}
    batch = Map.fetch!(state.batches, number)
    alert = state.alert
    busy = busy(state, number)

    task =
      Task.Supervisor.async_nolink(Push.TaskSupervisor, fn -> send_alerts(batch, alert, busy) end)

    %{state | sending: %{task.ref => number}}
  catch
    # `state` is the argument here, with the batch still among those that
    # are ready, so it is taken out again: it waits like any other that
    # did not go.
    :exit, reason ->
      Logger.warning(
        "Telling of new logins did not start: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )

      %{state | ready: ready}
      |> tell_again(Map.fetch!(state.batches, number))
      |> send_next()
  end

  defp send_next(state), do: state

  # Who the batches before `number` have yet to reach. A batch that has
  # not been planned is not known to be waiting for anybody.
  defp busy(state, number) do
    for {earlier, %{alerts: alerts}} <- state.batches,
        earlier < number,
        alerts != nil,
        %{to: to} <- alerts,
        key <- [:apps, :browsers, :subscriptions],
        id <- Map.get(to, key, []),
        reduce: %{apps: MapSet.new(), browsers: MapSet.new(), subscriptions: MapSet.new()} do
      busy -> Map.update!(busy, key, &MapSet.put(&1, id))
    end
  end

  defp tell_again(state, batch) do
    cond do
      batch.once? ->
        mark_alerted(batch)
        done(state, batch)

      System.monotonic_time(:millisecond) - batch.since > state.alert_for ->
        mark_alerted(batch)
        state |> give_up(batch) |> done(batch)

      true ->
        wait = Enum.at(state.alert_retries, batch.tries) || List.last(state.alert_retries)
        Process.send_after(self(), {:tell, batch.number}, wait)
        batch = %{batch | tries: batch.tries + 1}
        %{state | batches: Map.put(state.batches, batch.number, batch)}
    end
  end

  # The day is over. What nobody was told of stays unmarked, and is tried
  # once each time it is found again.
  defp give_up(state, batch) do
    {told, untold} = Enum.split_with(batch.logins, &(&1.id in batch.told))
    ids = fn logins -> Enum.map_join(logins, ", ", &Auth.short_id/1) end

    if told != [],
      do: Logger.error("Not every device could be told in a day of the logins #{ids.(told)}")

    if untold != [],
      do: Logger.error("Nobody could be told in a day of the logins #{ids.(untold)}")

    %{state | given_up: MapSet.union(state.given_up, MapSet.new(untold, & &1.id))}
  end

  # Nothing more is done about the batch. A login that was told of is not
  # found again, so nothing about it is kept.
  defp done(state, batch) do
    ids = MapSet.new(batch.logins, & &1.id)

    %{
      state
      | batches: Map.delete(state.batches, batch.number),
        telling: MapSet.difference(state.telling, ids),
        found: MapSet.difference(state.found, ids),
        given_up: MapSet.difference(state.given_up, batch.told)
    }
  end

  # Only those that somebody was told of: the rest are the next session's
  # to show.
  defp mark_alerted(%{logins: logins, told: told}) do
    logins |> Enum.filter(&(&1.id in told)) |> Auth.mark_alerted()
  rescue
    error ->
      Logger.warning(
        "Logins not marked as told of: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      :error
  catch
    :exit, reason ->
      Logger.warning(
        "Logins not marked as told of: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )

      :error
  end

  # In the task: sends a batch's alerts, all at once as far as
  # `Joseph.Push.Slots` allows, and returns those with devices left to try
  # again and the ids of the logins that somebody was told of. Each send
  # has a time limit of its own (`Joseph.Push.tell/2`), so this ends.
  defp send_alerts(batch, alert, busy) do
    alerts = batch.alerts || plan(batch)
    busy = %{busy | browsers: MapSet.union(busy.browsers, holders(busy.subscriptions))}

    results =
      alerts
      |> Task.async_stream(&send_alert(&1, alert, busy),
        max_concurrency: max(length(alerts), 1),
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    {Enum.flat_map(results, &elem(&1, 0)), results |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()}
  end

  # Those left are tried again by their subscriptions, which the browser
  # takes with it when it logs in again, and not by their devices, so a
  # subscription that took it is not sent it again.
  defp send_alert(%{notification: notification, to: to, logins: logins} = entry, alert, busy) do
    {later, now} = split_busy(to, busy)

    result =
      if Enum.all?(Map.values(now), &(&1 == [])),
        do: %{told: false},
        else: alert.(notification, now)

    left =
      for key <- [:apps, :browsers, :subscriptions],
          into: %{},
          do: {key, Map.get(result, key, []) ++ Map.get(later, key, [])}

    left = if Enum.all?(Map.values(left), &(&1 == [])), do: [], else: [%{entry | to: left}]
    {left, if(result.told, do: logins, else: [])}
  end

  # The part of `to` that an older batch has yet to reach, and the rest.
  defp split_busy(to, busy) do
    holders = to |> Map.get(:subscriptions, []) |> Push.holders()

    waits? = fn
      :apps, id -> id in busy.apps
      :browsers, id -> id in busy.browsers
      :subscriptions, id -> id in busy.subscriptions or Map.get(holders, id) in busy.browsers
    end

    for {key, ids} <- to, reduce: {%{}, %{}} do
      {later, now} ->
        {wait, go} = Enum.split_with(ids, &waits?.(key, &1))
        {Map.put(later, key, wait), Map.put(now, key, go)}
    end
  end

  defp holders(subscriptions) do
    if MapSet.size(subscriptions) == 0,
      do: MapSet.new(),
      else: subscriptions |> MapSet.to_list() |> Push.holders() |> Map.values() |> MapSet.new()
  end

  # Who is told what. A plan made again is only for the logins nobody has
  # been told of, so that what was told is not told twice.
  defp plan(batch) do
    case Enum.reject(batch.logins, &(&1.id in batch.told)) do
      [] -> []
      logins -> login_alerts(logins, reachable(logins), batch.found)
    end
  end

  # The devices that were there for one of the logins and that a
  # notification can reach.
  defp reachable(logins) do
    case Push.reachable() |> MapSet.to_list() do
      [] -> []
      ids -> Auth.there_for(logins, ids)
    end
  end

  @doc """
  Which of `recipients` is told what of the new `logins`, as a list of
  `%{notification: notification, to: to, logins: ids}`, where `to` is what
  `Joseph.Push.tell/2` takes and `logins` are the ids of the logins the
  notification is about. Each is told of the logins it was logged in
  for (`Joseph.Auth.there_for?/2`) in the order they were made, and those
  with the same ones to be told of share a notification. A device whose
  page has shown a login that is among the ids `found` is not told of it:
  such a login may be old, and the device's notifications only just
  turned on.
  """
  def login_alerts(logins, recipients, found \\ MapSet.new()) do
    logins = Enum.sort_by(logins, & &1.login_seq)

    recipients
    |> Enum.group_by(
      fn device ->
        for %{login_seq: seq} = login <- logins,
            Auth.there_for?(device, login),
            login.id not in found or (device.logins_seen_seq || 0) < seq,
            do: seq
      end,
      & &1.id
    )
    |> Map.delete([])
    |> Enum.sort()
    |> Enum.map(fn {seqs, ids} ->
      seqs = MapSet.new(seqs)
      logins = Enum.filter(logins, &(&1.login_seq in seqs))

      %{
        notification: notification(logins),
        to: %{apps: ids, browsers: ids},
        logins: Enum.map(logins, & &1.id)
      }
    end)
  end

  defp schedule_alert(%{alert_timer: nil} = state) do
    next =
      case state.alerted_at do
        nil -> 0
        at -> at + state.alert_interval - System.monotonic_time(:millisecond)
      end

    %{state | alert_timer: Process.send_after(self(), :alert, max(state.alert_grace, next))}
  end

  defp schedule_alert(state), do: state

  defp decide(item, state) do
    case Presence.activity() do
      :away ->
        send_out(state, item.notification, seen_in(item.event), [item])
        sent(state, item.notification)

      {:active, views, until} ->
        Logger.debug("Notification held back while the user is present: #{item.notification.tag}")
        held = if seen?(item, views), do: state.held, else: state.held ++ [item]
        schedule(%{state | held: held}, until)
    end
  end

  # Held messages that a page in use shows are seen. When no page is in
  # use any longer, what is left goes out as one catch-up.
  defp review(%{held: []} = state), do: state

  defp review(state) do
    case Presence.activity() do
      {:active, views, until} ->
        schedule(%{state | held: Enum.reject(state.held, &seen?(&1, views))}, until)

      :away ->
        state =
          case catch_up(state.held) do
            nil ->
              state

            {notification, seen_in} ->
              send_out(state, notification, seen_in, state.held)
              state |> sent(notification) |> standing_for(notification, state.held)
          end

        %{state | held: []}
    end
  end

  # A catch-up that is only about requests is remembered with the
  # requests it stands for. Any other notification with the tag takes
  # its place, and with it the memory.
  defp standing_for(state, %{tag: "catch-up", category: "permission"}, held) do
    requests =
      for %{event: %{type: "permission_requested"} = event} = item <- held,
          still_relevant?(item),
          into: MapSet.new(),
          do: {event.session_id, event.seq}

    %{state | catch_up: requests}
  end

  defp standing_for(state, %{tag: "catch-up"}, _held), do: %{state | catch_up: nil}
  defp standing_for(state, _notification, _held), do: state

  defp seen?(%{event: %{type: "user_notified"}} = item, views),
    do: Enum.any?(seen_in(item.event), &(&1 in views))

  defp seen?(_item, _views), do: false

  defp schedule(%{held: []} = state, _until), do: state
  defp schedule(%{timer: timer} = state, _until) when timer != nil, do: state

  defp schedule(state, until) do
    delay = max(until - Presence.now(), 0) + 50
    %{state | timer: Process.send_after(self(), :review, delay)}
  end

  @doc """
  The one notification that stands for `held`, what was held back while
  the user was present, with the views it can be seen in, or `nil` when
  nothing is left to say. A permission request is left out once it has
  been decided or has expired.
  """
  def catch_up(held) do
    items = Enum.filter(held, &still_relevant?/1)
    messages = Enum.count(items, &(&1.event.type == "user_notified"))
    requests = length(items) - messages

    case items do
      [] ->
        nil

      [item] ->
        {item.notification, seen_in(item.event)}

      _ ->
        parts =
          [
            messages > 0 && plural(messages, "new message", "new messages") <> " from Joseph",
            requests > 0 &&
              plural(requests, "task needs", "tasks need") <> " your decision"
          ]
          |> Enum.filter(& &1)

        {%{
           title: "Joseph",
           body: Enum.join(parts, ", and ") <> ".",
           url: "/",
           tag: "catch-up",
           # With a message in it, reading the conversation takes it
           # back. One that is only about requests stays until they are
           # decided, as a request's own notification does.
           category: if(messages > 0, do: "message", else: "permission")
         }, ["dashboard"]}
    end
  end

  defp still_relevant?(%{event: %{type: "permission_requested"} = event}) do
    event.session_id
    |> Sessions.open_permissions()
    |> Enum.any?(&(&1.seq == event.seq))
  end

  defp still_relevant?(_item), do: true

  defp plural(1, one, _many), do: "1 " <> one
  defp plural(n, _one, many), do: "#{n} " <> many

  @doc """
  The notification an event calls for, or `nil`. A message of Joseph's
  that goes straight to Later in the Needs you list calls for none: the
  user is notified when its row comes back (`Joseph.Needs.check/2`).
  """
  def notification(%{type: "user_notified"} = event) do
    unless is_map(get(event, "later")) do
      %{
        title: "Joseph",
        body: event |> get("message") |> body(),
        url: "/",
        tag: "message-#{event.session_id}-#{event.seq}",
        category: "message"
      }
    end
  end

  def notification(%{type: "permission_requested"} = event) do
    session = Sessions.get_session(event.session_id)
    name = (session && session.name) || "A task"

    %{
      title: "#{masked(name)} needs your decision",
      body:
        JosephWeb.PermissionView.notice(get(event, "tool_name"), get(event, "screen") == true),
      url: "/sessions/#{event.session_id}",
      tag: permission_tag(event.session_id, event.seq),
      category: "permission"
    }
  end

  # New devices, in the order they logged in. How and when come first,
  # since the server knows them; the name is what the browser reported,
  # masked all the same. Nothing of the link, code or password.
  def notification(%Device{} = device), do: notification([device])

  def notification([%Device{} = device]) do
    %{
      title: "New login #{Auth.how(device)}",
      body:
        String.slice(
          "At #{Auth.login_time(device)}, #{Auth.reported_as(device)} " <>
            "(#{id_words(device)}). " <>
            "If this was not you, log it out in Settings.",
          0,
          @body_chars
        ),
      url: "/?settings=1",
      tag: "login-#{device.id}",
      category: "login"
    }
  end

  def notification([%Device{} = first | _] = devices) do
    %{
      title: "#{length(devices)} new logins",
      body: several(devices),
      url: "/?settings=1",
      tag: "login-#{first.id}",
      category: "login"
    }
  end

  def notification(_event), do: nil

  # The first few logins by their IDs, which find them in Settings, and how
  # many more there are. The names the browsers gave, which can be long and
  # which whoever logged in chose, are in it only when there is room for
  # them all, so that they never push an ID out.
  defp several(devices) do
    {named, more} = Enum.split(devices, @named_logins)
    said = for device <- named, do: {login_words(device), Auth.reported_as(device)}
    more = if more == [], do: "", else: " And #{length(more)} more, listed there."

    body = fn lines ->
      "If one was not you, log it out in Settings. " <> Enum.join(lines, " ") <> more
    end

    with_names = body.(for {words, name} <- said, do: "#{words}, #{name}.")

    if String.length(with_names) <= @body_chars,
      do: with_names,
      else: body.(for {words, _name} <- said, do: words <> ".")
  end

  defp login_words(device),
    do: "#{id_words(device)} #{Auth.how(device)} at #{Auth.login_time(device)}"

  defp id_words(%Device{id: nil}), do: "no ID"
  defp id_words(%Device{} = device), do: "ID #{Auth.short_id(device)}"

  # A request's notification is known by the number of the event that
  # asked, which the event that decides it names.
  defp permission_tag(session_id, seq), do: "permission-#{session_id}-#{seq}"

  # A message, masked and then cut, or the generic words when it cannot
  # be checked in time or is not text.
  defp body(message) when is_binary(message) do
    case Secrets.mask(message, timeout: @mask_timeout) do
      {:ok, masked} -> JosephWeb.PermissionView.cut(masked, @body_chars)
      {:error, _reason} -> @generic_body
    end
  end

  defp body(_message), do: @generic_body

  defp masked(text), do: Secrets.masked(text, timeout: @mask_timeout)

  # The apps' part is a row in their outbox, written here and now, so
  # that what this process does next, a withdrawal among it, comes after
  # it. The browsers' part waits on push services, so it happens away
  # from this process. `items` are what the notification is about, and
  # none of them had been seen by now.
  defp send_out(%{deliver: nil} = state, notification, seen_in, items) do
    %{marks: marks, retries: retries} = state
    sent_at = System.monotonic_time()

    number =
      if notification.tag == "catch-up", do: :atomics.add_get(marks, @catch_up_mark, 1)

    Push.to_apps(notification, seen_in: seen_in)

    Task.Supervisor.start_child(Push.TaskSupervisor, fn ->
      Push.to_browsers(notification,
        seen_in: seen_in,
        retries: retries,
        wanted: fn ->
          read? = :atomics.get(marks, @read_mark) >= sent_at
          newest? = number in [nil, :atomics.get(marks, @catch_up_mark)]
          newest? and wanted?(items, read?)
        end
      )
    end)
  end

  defp send_out(%{deliver: deliver}, notification, seen_in, _items),
    do: deliver.(notification, seen_in)

  # Whether a notification is still worth sending late: one of the things
  # it is about is neither decided nor read. A database that does not
  # answer is no reason to drop it.
  defp wanted?(items, read?) do
    views =
      case Presence.activity() do
        {:active, views, _until} -> views
        :away -> []
      end

    views = if read?, do: ["dashboard" | views], else: views
    Enum.any?(items, &(still_relevant?(&1) and not seen?(&1, views)))
  rescue
    _error -> true
  end

  @doc """
  The views that already show what an event's notification is about. A
  device with one of them on screen is not notified.
  """
  def seen_in(%{type: "user_notified"}), do: ["dashboard"]

  def seen_in(%{type: "permission_requested"} = event),
    do: ["dashboard", "session:" <> event.session_id]

  def seen_in(_event), do: []

  defp get(event, key) do
    event.payload[key] || event.payload[String.to_existing_atom(key)]
  end
end
