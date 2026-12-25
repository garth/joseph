defmodule Joseph.Subscriptions.Handler do
  @moduledoc """
  The `tortoise311` handler of the server's MQTT connection
  (`Joseph.Subscriptions.Connection`): hands each message to
  `Joseph.Subscriptions.Dispatcher`, and tells the connection when the
  broker is reached or lost.

  `tortoise311` reads a whole packet into memory before it calls the
  handler, and has no limit of its own on a packet's size, so the limit
  that matters is the broker's (`max_packet_size` in mosquitto).
  """

  use Tortoise311.Handler

  require Logger

  alias Joseph.Subscriptions.Dispatcher

  @impl true
  def init(opts), do: {:ok, Map.new(opts)}

  @impl true
  def connection(status, state) do
    send(state.owner, {:mqtt_status, status})
    {:ok, state}
  end

  @impl true
  def subscription({:error, reason}, filter, state) do
    Logger.warning(
      "The MQTT broker refused the subscription to #{filter}: #{Joseph.Failure.name(reason)}"
    )

    {:ok, state}
  end

  def subscription(_status, _filter, state), do: {:ok, state}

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
      Dispatcher.deliver(state.dispatcher, %{topic: topic, payload: payload})
    end

    {:ok, state}
  end

  @impl true
  def terminate(_reason, _state), do: :ok
end
