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
  expires, and those for Joseph's messages, the catch-up among them, when
  a page in use shows the conversation on any device.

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
  by default it calls `Joseph.Push.notify/2` in a task. `opts[:withdraw]`
  is the function that takes notifications back, given `{:tag, tag}` or
  `{:category, category}`; by default it calls `Joseph.Push.withdraw/1`
  in a task. `opts[:name]` names the process.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Sessions.subscribe_all()
    Phoenix.PubSub.subscribe(Joseph.PubSub, Presence.topic())

    {:ok,
     %{
       deliver: Keyword.get(opts, :deliver, &send_later/2),
       withdraw: Keyword.get(opts, :withdraw, &withdraw_later/1),
       held: [],
       timer: nil,
       # Whether a notification for a message may still be showing
       # somewhere. Nothing remembers across a restart, so it starts as
       # yes, and the first look at the conversation clears whatever is.
       showing: true
     }}
  end

  @impl true
  # A permission request was decided or ran out: its notification says
  # nothing true any more.
  def handle_info({:session_event, %{type: type} = event}, state)
      when type in ["permission_answered", "permission_expired"] do
    case get(event, "request") do
      seq when is_integer(seq) -> state.withdraw.({:tag, permission_tag(event.session_id, seq)})
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:session_event, event}, state) do
    case notification(event) do
      nil -> {:noreply, state}
      notification -> {:noreply, decide(%{event: event, notification: notification}, state)}
    end
  end

  # A page came, went or reported on itself.
  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, state),
    do: {:noreply, state |> read() |> review()}

  # The last page in use may have run out of its idle window.
  def handle_info(:review, state), do: {:noreply, review(%{state | timer: nil})}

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
              sent(state, notification)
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

        {%{
           title: "Joseph",
           body: Enum.join(parts, ", and ") <> ".",
           url: "/",
           tag: "catch-up",
           # It opens the conversation, so reading the conversation
           # takes it back.
           category: "message"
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
    tool = get(event, "tool_name") || "a tool"

    %{
      title: "#{masked(name)} needs your decision",
      body: "It wants to use #{masked(tool)}.",
      url: "/sessions/#{event.session_id}",
      tag: permission_tag(event.session_id, event.seq),
      category: "permission"
    }
  end

  def notification(_event), do: nil

  # A request's notification is known by the number of the event that
  # asked, which the event that decides it names.
  defp permission_tag(session_id, seq), do: "permission-#{session_id}-#{seq}"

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

  defp withdraw_later(target) do
    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn -> Push.withdraw(target) end)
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
