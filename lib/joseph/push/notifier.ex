defmodule Joseph.Push.Notifier do
  @moduledoc """
  Turns what happens in sessions into notifications for the user.

  Two things are worth interrupting someone for: the coordinator has said
  something to them, and an agent is waiting to be allowed to do
  something. Everything else reaches the user through the coordinator,
  which is the only voice they hear from.
  """

  use GenServer

  alias Joseph.Push
  alias Joseph.Sessions

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    Sessions.subscribe_all()
    {:ok, nil}
  end

  @impl true
  def handle_info({:session_event, event}, state) do
    case notification(event) do
      nil -> :ok
      notification -> send_later(notification, seen_in(event))
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc "The notification an event calls for, or `nil`."
  def notification(%{type: "user_notified"} = event) do
    %{
      title: "Joseph",
      body: event |> get("message") |> to_string() |> String.slice(0, 300),
      url: "/",
      tag: "message-#{event.session_id}-#{event.seq}"
    }
  end

  def notification(%{type: "permission_requested"} = event) do
    session = Sessions.get_session(event.session_id)
    name = (session && session.name) || "A task"

    %{
      title: "#{name} needs your decision",
      body: "It wants to use #{get(event, "tool_name") || "a tool"}.",
      url: "/sessions/#{event.session_id}",
      tag: "permission-#{event.session_id}-#{event.seq}"
    }
  end

  def notification(_event), do: nil

  # Sending waits on the push service, so it happens away from this
  # process.
  defp send_later(notification, seen_in) do
    Task.Supervisor.start_child(Joseph.Push.TaskSupervisor, fn ->
      Push.notify(notification, seen_in: seen_in)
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
