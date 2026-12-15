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
  one logged out since (`Joseph.Push.notify/2`'s `:logged_in_at`), and
  a push service that does not answer is tried again for a few minutes.
  Both settings are under `config :joseph, :login_alert`. What is
  gathered lives in this process, so a restart in those seconds loses
  the notification; the pages still show the login when they connect
  (`Joseph.Auth.unseen_logins/1`).

  A notification passes through the push service of the user's browser
  and shows on a locked screen, so its text is masked as an agent's copy
  of the history is (`Joseph.Secrets`): a message is masked whole and
  then cut to 300 characters, so that a cut never leaves part of a
  secret the whole would have matched. A message that cannot be checked
  within `@mask_timeout` goes out as "New message from Joseph", never as
  written.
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
  by default it calls `Joseph.Push.notify/2` in a task. `opts[:alert]`
  is the function that tells the other devices of new ones, given the
  notification and the new devices, oldest first; by default it calls
  `Joseph.Push.notify/2` in a task for the devices logged in before
  them. `opts[:alert_grace]` and `opts[:alert_interval]` override the
  `:grace` and `:interval` of `config :joseph, :login_alert`.
  `opts[:name]` names the process.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Sessions.subscribe_all()
    Phoenix.PubSub.subscribe(Joseph.PubSub, Presence.topic())
    Auth.subscribe()

    config = Application.get_env(:joseph, :login_alert, [])

    {:ok,
     %{
       deliver: Keyword.get(opts, :deliver, &send_later/2),
       alert: Keyword.get(opts, :alert, &alert_later/2),
       alert_grace: Keyword.get(opts, :alert_grace, Keyword.get(config, :grace, 10_000)),
       alert_interval: Keyword.get(opts, :alert_interval, Keyword.get(config, :interval, 60_000)),
       held: [],
       timer: nil,
       # New devices not told of yet, newest first; the timer that sends
       # them; when the last notice of a login went.
       logins: [],
       alert_timer: nil,
       alerted_at: nil
     }}
  end

  @impl true
  def handle_info({:session_event, event}, state) do
    case notification(event) do
      nil -> {:noreply, state}
      notification -> {:noreply, decide(%{event: event, notification: notification}, state)}
    end
  end

  # Gathered for a moment and sent, whoever is present: see the
  # moduledoc.
  def handle_info({:device_logged_in, %Device{} = device}, state) do
    {:noreply, schedule_alert(%{state | logins: [device | state.logins]})}
  end

  def handle_info(:alert, state) do
    devices = Enum.reverse(state.logins)
    if devices != [], do: state.alert.(notification(devices), devices)

    {:noreply,
     %{state | logins: [], alert_timer: nil, alerted_at: System.monotonic_time(:millisecond)}}
  end

  # A page came, went or reported on itself.
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, %{held: []} = state),
    do: {:noreply, state}

  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, state),
    do: {:noreply, review(state)}

  # The last page in use may have run out of its idle window.
  def handle_info(:review, state), do: {:noreply, review(%{state | timer: nil})}

  def handle_info(_message, state), do: {:noreply, state}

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
        state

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
        case catch_up(state.held) do
          nil -> :ok
          {notification, seen_in} -> state.deliver.(notification, seen_in)
        end

        %{state | held: []}
    end
  end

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

        {%{title: "Joseph", body: Enum.join(parts, ", and ") <> ".", url: "/", tag: "catch-up"},
         ["dashboard"]}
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
      tag: "message-#{event.session_id}-#{event.seq}"
    }
  end

  def notification(%{type: "permission_requested"} = event) do
    session = Sessions.get_session(event.session_id)
    name = (session && session.name) || "A task"
    {tool, _via} = JosephWeb.PermissionView.names(get(event, "tool_name"))

    %{
      title: "#{masked(name)} needs your decision",
      body: permission_body(event, tool),
      url: "/sessions/#{event.session_id}",
      tag: "permission-#{event.session_id}-#{event.seq}"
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
          "At #{Auth.login_time(device)}, #{Auth.reported_as(device)}. " <>
            "If this was not you, log it out in Settings.",
          0,
          @body_chars
        ),
      url: "/?settings=1",
      tag: "login-#{device.id}"
    }
  end

  def notification([%Device{} = first | _] = devices) do
    lines = Enum.map_join(devices, " ", &(capitalise(Auth.login_line(&1)) <> "."))

    %{
      title: "#{length(devices)} new logins",
      body: String.slice("If one was not you, log it out in Settings. " <> lines, 0, @body_chars),
      url: "/?settings=1",
      tag: "login-#{first.id}"
    }
  end

  def notification(_event), do: nil

  defp capitalise(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # What the tool is asked to do, in a line: the command, file or address.
  # Masked and cut like a message, and the plain words when that fails.
  defp permission_body(event, tool) do
    name = get(event, "tool_name")
    summary = JosephWeb.PermissionView.summary(name, get(event, "tool_input"))
    lead = if JosephWeb.PermissionView.build(name, nil).title?, do: "", else: "It wants to use "

    stop = if summary == elem(JosephWeb.PermissionView.names(name), 0), do: ".", else: ""

    case Secrets.mask(lead <> summary <> stop, timeout: @mask_timeout) do
      {:ok, masked} -> String.slice(masked, 0, @body_chars)
      {:error, _reason} -> "It wants to use #{masked(tool)}."
    end
  rescue
    _ -> "It wants to use #{masked(tool)}."
  end

  # A message, masked and then cut, or the generic words when it cannot
  # be checked in time or is not text.
  defp body(message) when is_binary(message) do
    case Secrets.mask(message, timeout: @mask_timeout) do
      {:ok, masked} -> String.slice(masked, 0, @body_chars)
      {:error, _reason} -> @generic_body
    end
  end

  defp body(_message), do: @generic_body

  defp masked(text) when is_binary(text), do: Secrets.masked(text, timeout: @mask_timeout)
  defp masked(_other), do: "a tool"

  # Sending waits on the push service, so it happens away from this
  # process.
  defp send_later(notification, seen_in) do
    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn ->
      Push.notify(notification, seen_in: seen_in)
    end)
  end

  # A notice of a login is worth trying again for a few minutes.
  @alert_retries [2_000, 10_000, 30_000, 120_000]

  defp alert_later(notification, [%Device{} = first | _] = devices) do
    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn ->
      Push.notify(notification,
        except: devices,
        logged_in_at: first.inserted_at,
        retries: @alert_retries
      )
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
