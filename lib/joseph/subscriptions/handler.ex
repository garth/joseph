defmodule Joseph.Subscriptions.Handler do
  @moduledoc """
  The `tortoise311` handler of the server's MQTT connection
  (`Joseph.Subscriptions.Connection`): hands each message to
  `Joseph.Subscriptions.Dispatcher`, and tells the connection when the
  broker is reached or lost.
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
    Logger.warning("The MQTT broker refused the subscription to #{filter}: #{inspect(reason)}")
    {:ok, state}
  end

  def subscription(_status, _filter, state), do: {:ok, state}

  @impl true
  def handle_message(levels, payload, state) do
    Dispatcher.deliver(state.dispatcher, %{topic: Enum.join(levels, "/"), payload: payload})
    {:ok, state}
  end

  @impl true
  def terminate(_reason, _state), do: :ok
end
