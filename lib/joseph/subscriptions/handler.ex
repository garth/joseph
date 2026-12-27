defmodule Joseph.Subscriptions.Handler do
  @moduledoc """
  The `tortoise311` handler of the server's MQTT connection
  (`Joseph.Subscriptions.Connection`): hands each message to
  `Joseph.Subscriptions.Dispatcher`, and tells the connection when the
  broker is reached or lost.

  A broker sends its retained copy of each topic again after a
  subscribe, and `tortoise311` does not pass a message's retain flag on.
  So a message that comes within `:subscribe_window` milliseconds
  (#{5_000} unless given) of the connection coming up, or of the broker
  accepting a subscription, is handed on with `after_subscribe: true`:
  it may be such a copy. `Joseph.Subscriptions.Starter` decides.

  `tortoise311` reads a whole packet into memory before it calls the
  handler, and has no limit of its own on a packet's size, so the limit
  that matters is the broker's (`max_packet_size` in mosquitto).
  """

  use Tortoise311.Handler

  require Logger

  alias Joseph.Subscriptions.Dispatcher

  @impl true
  def init(opts) do
    {:ok, opts |> Map.new() |> Map.put_new(:subscribe_window, 5_000) |> Map.put(:subscribed, nil)}
  end

  @impl true
  def connection(status, state) do
    send(state.owner, {:mqtt_status, status})
    {:ok, if(status == :up, do: subscribed(state), else: state)}
  end

  @impl true
  def subscription({:error, reason}, filter, state) do
    Logger.warning(
      "The MQTT broker refused the subscription to #{filter}: #{Joseph.Failure.name(reason)}"
    )

    {:ok, state}
  end

  def subscription(:down, _filter, state), do: {:ok, state}
  def subscription(_accepted, _filter, state), do: {:ok, subscribed(state)}

  defp subscribed(state), do: %{state | subscribed: System.monotonic_time(:millisecond)}

  defp after_subscribe?(%{subscribed: nil}), do: true

  defp after_subscribe?(state),
    do: System.monotonic_time(:millisecond) - state.subscribed < state.subscribe_window

  # `tortoise311` gives an empty payload as `nil`. A payload over the
  # dispatcher's limit is dropped here, so that it is never copied into
  # the dispatcher's mailbox.
  @impl true
  def handle_message(levels, payload, state) do
    topic = Enum.join(levels, "/")
    payload = payload || ""

    if byte_size(payload) > Dispatcher.max_payload() do
      Logger.warning("Dropped a message on #{topic}: it is larger than 64 KB")
    else
      Dispatcher.deliver(state.dispatcher, %{
        topic: topic,
        payload: payload,
        after_subscribe: after_subscribe?(state)
      })
    end

    {:ok, state}
  end

  @impl true
  def terminate(_reason, _state), do: :ok
end
