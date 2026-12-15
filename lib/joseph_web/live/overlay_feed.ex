defmodule JosephWeb.OverlayFeed do
  @moduledoc """
  Passes broadcasts on to an overlay's LiveComponent. A component cannot
  subscribe to anything: it runs in its page's process and hears only
  what the page hands it. So the overlay's `on_mount/4`, in the `:device`
  live_session, calls `attach/3`, which subscribes the page to a
  `Phoenix.PubSub` topic and hooks the page's `handle_info`. Each message
  that `match` picks out goes on to the component with `send_update/3`,
  as the next-schedule button does for schedule runs
  (`JosephWeb.NextScheduleComponent`).

  The messages that arrive close together are handed on together, in one
  update a little later (`:flush_ms`, 150 by default), so that a burst,
  such as Joseph saving a dozen memories at once, draws the overlay once
  and not once for each. The component gets `changed:`, the list of what
  `match` answered for each message, each once, in the order they came.

  The component decides what to do with it. While it is closed it should
  do nothing, and while the user is typing in it it should keep what has
  been typed.

      def on_mount(:default, _params, _session, socket) do
        {:cont,
         OverlayFeed.attach(socket, :memory_overlay,
           topic: Memory.topic(),
           component: __MODULE__,
           id: @id,
           match: fn
             {:memory_changed, scope} -> {:ok, scope}
             _other -> :skip
           end
         )}
      end

  Tests set `config :joseph, :overlay_feed, flush_ms: 0`, which hands
  each message on at once, by itself, so one `render/1` after a
  broadcast shows it.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, send_update: 2]

  @default_flush_ms 150

  @doc """
  Subscribes the page to `topic` and hands what `match` picks out to the
  component (`component`, `id`). `name` names the hook, and must differ
  between overlays. Does nothing on the first, disconnected render.
  """
  def attach(socket, name, opts) do
    if connected?(socket) do
      topic = Keyword.fetch!(opts, :topic)
      component = Keyword.fetch!(opts, :component)
      id = Keyword.fetch!(opts, :id)
      match = Keyword.fetch!(opts, :match)
      Phoenix.PubSub.subscribe(Joseph.PubSub, topic)

      attach_hook(socket, name, :handle_info, fn message, socket ->
        handle(message, socket, name, component, id, match)
      end)
    else
      socket
    end
  end

  defp handle({__MODULE__, :flush, name}, socket, name, component, id, _match) do
    case Process.delete({__MODULE__, name}) do
      [_ | _] = pending -> send_update(component, id: id, changed: Enum.reverse(pending))
      _none -> :ok
    end

    {:halt, socket}
  end

  defp handle(message, socket, name, component, id, match) do
    case match.(message) do
      {:ok, key} ->
        hand_on(name, component, id, key, flush_ms())
        {:halt, socket}

      :skip ->
        {:cont, socket}
    end
  end

  # With no wait (the tests), each message goes on by itself, at once.
  defp hand_on(_name, component, id, key, 0), do: send_update(component, id: id, changed: [key])

  defp hand_on(name, _component, _id, key, wait) do
    pending = Process.get({__MODULE__, name}, [])
    if pending == [], do: Process.send_after(self(), {__MODULE__, :flush, name}, wait)
    unless key in pending, do: Process.put({__MODULE__, name}, [key | pending])
  end

  defp flush_ms do
    :joseph |> Application.get_env(:overlay_feed, []) |> Keyword.get(:flush_ms, @default_flush_ms)
  end
end
