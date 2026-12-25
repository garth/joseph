defmodule Joseph.CrashingStatem do
  @moduledoc "A `gen_statem` that crashes on any event, for the tests of the log."

  @behaviour :gen_statem

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init(data), do: {:ok, :ready, data}

  @impl true
  def handle_event(_type, _content, _state, data), do: raise("bad line: " <> data)
end
