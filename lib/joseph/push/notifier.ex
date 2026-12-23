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
  browsers' part, which waits on push services, runs in a task.

  A third thing is never held back for a page in use: a new device has
  logged in (`Joseph.Auth.subscribe/0`), because the person at a page is
  the one who needs to know when the login was not theirs. It says how
  the device logged in and when, then the name its browser reported
  (`Joseph.Auth.login_line/1`), and opens the settings, where the device
  can be logged out.

  It is not sent the instant the login happens. Logins are gathered for
  `:grace` milliseconds (10 seconds), and for at least `:interval` (a
  minute) after the last such notification, and go out as one
  notification that names each of them. The
  wait also lets a browser that has just logged in again claim the push
  subscription its old device record held (`JosephWeb.Auth`), so that it
  is not told of its own login. The new devices are not told. Every
  device that was logged in when the first of them logged in is, even
  one logged out since (`Joseph.Push.to_browsers/2`'s `:logged_in_at`),
  and a push service that does not answer is tried again for a few
  minutes. Each of the new devices is told of those that logged in after
  it, which it was there for (`login_alerts/1`). The Android apps are
  told as well, through their outbox, with the category `"login"`, which
  reading the conversation does not take back. An app whose device has
  been logged out since is not told: the outbox hands nothing to the app
  of a device that is logged out. Both settings are under `config
  :joseph, :login_alert`.

  A device's login is marked as told of (`alerted_at`) once its
  notifications are queued for the apps and the browsers' task has
  started. One the server had not told of when it stopped is told of
  when it starts again, if it was in the last day. The browsers' retries
  run in that task, so a restart while they run loses those. The pages
  show the login when they connect, whatever happened to the
  notification (`Joseph.Auth.unseen_logins/1`).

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

  @doc """
  Starts the notifier. `opts[:deliver]` is the function that sends a
  notification, given the notification and the views it can be seen in;
  by default it queues it for the apps (`Joseph.Push.to_apps/2`) and
  sends it to the browsers in a task (`Joseph.Push.to_browsers/2`).
  `opts[:withdraw]` is the function that takes notifications back, given
  `{:tag, tag}` or `{:category, category}`; by default it is
  `Joseph.Push.withdraw/1`. `opts[:prune_every]` is how often what the
  apps' outbox has kept long enough is deleted, an hour unless given, and
  `nil` for never. `opts[:alert]` is the function that tells devices of
  new ones, called for each entry of `login_alerts/1` with its
  notification and its `to`; by default it queues it for the apps of
  those devices and sends it, in a task, to their browsers.
  `opts[:replay]`, which the application's notifier is started with, has
  it tell at once of the logins of the last day that a run before had
  not told of (`Joseph.Auth.unalerted_logins/1`). `opts[:alert_grace]` and `opts[:alert_interval]`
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
      deliver: Keyword.get(opts, :deliver, &deliver/2),
      withdraw: Keyword.get(opts, :withdraw, &Push.withdraw/1),
      prune_every: prune_every,
      alert: Keyword.get(opts, :alert, &alert_later/2),
      alert_grace: Keyword.get(opts, :alert_grace, Keyword.get(config, :grace, 10_000)),
      alert_interval: Keyword.get(opts, :alert_interval, Keyword.get(config, :interval, 60_000)),
      held: [],
      timer: nil,
      # The requests a catch-up that was only about requests stood for,
      # while any of them is still open. Its notification is taken back
      # when the last is decided.
      catch_up: nil,
      # Whether a notification for a message may still be showing
      # somewhere. Nothing remembers across a restart, so it starts as
      # yes, and the first look at the conversation clears whatever is.
      showing: true,
      # New devices not told of yet, newest first; the timer that sends
      # them; when the last notice of a login went.
      logins: [],
      alert_timer: nil,
      alerted_at: nil
    }

    {:ok, if(Keyword.get(opts, :replay, false), do: replay(state), else: state)}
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
  def handle_info({:device_logged_in, %Device{} = device}, state) do
    if Enum.any?(state.logins, &(&1.id == device.id)),
      do: {:noreply, state},
      else: {:noreply, schedule_alert(%{state | logins: [device | state.logins]})}
  end

  def handle_info(:alert, state) do
    devices = Enum.reverse(state.logins)

    if devices != [] do
      for %{notification: notification, to: to} <- login_alerts(devices),
          do: state.alert.(notification, to)

      mark_alerted(devices)
    end

    {:noreply,
     %{state | logins: [], alert_timer: nil, alerted_at: System.monotonic_time(:millisecond)}}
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
      error -> Logger.warning("The apps' outbox was not pruned: #{Exception.message(error)}")
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # While a page in use shows the conversation, the user has read what
  # Joseph said, so notifications for its messages are taken back.
  defp read(%{showing: false} = state), do: state

  defp read(state) do
    case Presence.activity() do
      {:active, views, _until} ->
        if "dashboard" in views do
          state.withdraw.({:category, "message"})
          %{state | showing: false}
        else
          state
        end

      :away ->
        state
    end
  end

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

  # The logins a run of the server before this one had not told of yet,
  # gathered again as if they had just happened.
  defp replay(state) do
    case Auth.unalerted_logins() do
      [] -> state
      devices -> schedule_alert(%{state | logins: Enum.reverse(devices)})
    end
  rescue
    error ->
      Logger.warning("Logins not told of before were not looked for: #{Exception.message(error)}")
      state
  end

  defp mark_alerted(devices) do
    Auth.mark_alerted(devices)
  rescue
    error -> Logger.warning("Logins not marked as told of: #{Exception.message(error)}")
  end

  @doc """
  Who is told what of the new `devices`, oldest first, as a list of
  `%{notification: notification, to: to}`, where `to` is the options
  `Joseph.Push.to_browsers/2` takes. The devices logged in before the
  first of them are told of them all. Each of them is told of those that
  logged in after it, since it was logged in when they did, and of
  nothing before it, which is its own login or one it was not there for.
  """
  def login_alerts([%Device{} = first | _] = devices) do
    others = %{
      notification: notification(devices),
      to: [except: devices, logged_in_at: first.inserted_at]
    }

    each =
      for {device, i} <- Enum.with_index(devices),
          [%Device{} = next | _] = later <- [Enum.drop(devices, i + 1)],
          do: %{
            notification: notification(later),
            to: [device: device, logged_in_at: next.inserted_at]
          }

    [others | each]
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
        state.deliver.(item.notification, seen_in(item.event))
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
              state.deliver.(notification, seen_in)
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

  @doc "The notification an event calls for, or `nil`."
  def notification(%{type: "user_notified"} = event) do
    %{
      title: "Joseph",
      body: event |> get("message") |> body(),
      url: "/",
      tag: "message-#{event.session_id}-#{event.seq}",
      category: "message"
    }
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
  # masked all the same. Nothing of the link, code or password. The
  # advice comes before a list of several, so that the cut to
  # `@body_chars` takes the end of the list and not the advice.
  def notification(%Device{} = device), do: notification([device])

  def notification([%Device{} = device]) do
    %{
      title: "New login #{Auth.how(device)}",
      body:
        String.slice(
          "At #{Auth.login_time(device)}, #{Auth.reported_as(device)} " <>
            "(ID #{Auth.short_id(device)}). " <>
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
    lines = Enum.map_join(devices, " ", &(capitalise(Auth.login_line(&1)) <> "."))

    %{
      title: "#{length(devices)} new logins",
      body: String.slice("If one was not you, log it out in Settings. " <> lines, 0, @body_chars),
      url: "/?settings=1",
      tag: "login-#{first.id}",
      category: "login"
    }
  end

  def notification(_event), do: nil

  # A request's notification is known by the number of the event that
  # asked, which the event that decides it names.
  defp permission_tag(session_id, seq), do: "permission-#{session_id}-#{seq}"

  defp capitalise(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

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
  # from this process.
  defp deliver(notification, seen_in) do
    Push.to_apps(notification, seen_in: seen_in)

    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn ->
      Push.to_browsers(notification, seen_in: seen_in)
    end)
  end

  # A notice of a login is worth trying again for a few minutes.
  @alert_retries [2_000, 10_000, 30_000, 120_000]

  # The apps of the devices `to` names are queued it here, as in
  # `deliver/2`. Their outbox keeps it until the app has it, so it needs
  # no retries, and it hands nothing to the app of a device logged out
  # since, so they take no `:logged_in_at`. The browsers' part goes to
  # the devices logged in at that time.
  defp alert_later(notification, to) do
    Push.to_apps(notification, Keyword.take(to, [:device, :except]))

    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn ->
      Push.to_browsers(notification, Keyword.put(to, :retries, @alert_retries))
    end)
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
