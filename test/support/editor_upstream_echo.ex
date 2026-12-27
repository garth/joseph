defmodule Joseph.EditorUpstream.Echo do
  @moduledoc """
  The websocket of `Joseph.EditorUpstream`: it first sends a JSON account
  of the request that opened it, then sends back every frame it is sent,
  and tells the test of each (`{:editor_frame, data}`).
  The text `close` makes it close with code 4001, `ping` makes it ping,
  and `die` makes it go away with no close frame, as a killed editor does.
  """

  @behaviour WebSock

  @impl true
  def init({account, test}), do: {:push, {:text, Jason.encode!(account)}, test}

  @impl true
  def handle_in({"close", opcode: :text}, state), do: {:stop, :normal, {4001, "asked"}, state}
  def handle_in({"ping", opcode: :text}, state), do: {:push, {:ping, "are you there"}, state}
  def handle_in({"die", opcode: :text}, _state), do: Process.exit(self(), :kill)

  def handle_in({data, opcode: opcode}, test) do
    send(test, {:editor_frame, data})
    {:push, {opcode, data}, test}
  end

  @impl true
  def handle_control(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def terminate(_reason, _state), do: :ok
end
