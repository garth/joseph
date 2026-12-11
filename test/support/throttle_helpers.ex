defmodule Joseph.ThrottleHelpers do
  @moduledoc """
  Makes the app's login throttle (`Joseph.Auth.Throttle`) stop answering
  for the rest of a test, as it would while it is overloaded. Tests that
  use it cannot be async: the throttle and the setting are shared by every
  process.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Joseph.Auth.Throttle

  @doc "Suspends the throttle and shortens the wait for it to 50 ms."
  def stop_throttle_answering do
    Application.put_env(:joseph, :throttle_timeout, 50)
    :sys.suspend(Throttle)

    on_exit(fn ->
      :sys.resume(Throttle)
      Application.delete_env(:joseph, :throttle_timeout)
    end)
  end
end
