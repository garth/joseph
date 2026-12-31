defmodule Joseph.Subscriptions.HandlerTest do
  # The handler alone, as `tortoise311` calls it. The test stands for the
  # connection and for the dispatcher, and gets what would be cast to it.
  use ExUnit.Case, async: true

  alias Joseph.Subscriptions.Handler

  # Longer than any test takes, so that it ends only when a test says so.
  @window :timer.hours(1)

  @levels ["example", "scale", "kitchen", "reading"]

  defp handler(opts \\ []) do
    {:ok, state} = Handler.init([owner: self(), dispatcher: self()] ++ opts)
    state
  end

  defp message(state, payload \\ "80.5") do
    {:ok, state} = Handler.handle_message(@levels, payload, state)
    assert_received {:"$gen_cast", {:deliver, message, %DateTime{}}}
    {message, state}
  end

  # The state once the window has passed since the last subscribe.
  defp after_window(state), do: Map.update!(state, :subscribed, &(&1 - @window))

  test "a message is handed to the dispatcher with its topic, and the connection hears of the broker" do
    {:ok, state} = Handler.connection(:up, handler())
    assert_received {:mqtt_status, :up}

    assert {%{topic: "example/scale/kitchen/reading", payload: "80.5"}, state} = message(state)
    assert {%{payload: ""}, _state} = message(state, nil)
  end

  # The broker sends its retained copy of each topic after a subscribe,
  # and tortoise311 does not say which message that is.
  test "a message is marked for a while after the connection comes up, and no longer" do
    {:ok, state} = Handler.connection(:up, handler(subscribe_window: @window))
    assert {%{after_subscribe: true}, state} = message(state)

    assert {%{after_subscribe: false}, state} = message(after_window(state))

    # Lost and found again: the broker may have forgotten the session.
    {:ok, state} = Handler.connection(:down, state)
    assert {%{after_subscribe: false}, state} = message(state)
    {:ok, state} = Handler.connection(:up, state)
    assert {%{after_subscribe: true}, _state} = message(state)
  end

  test "a message is marked for a while after the broker accepts a subscription" do
    {:ok, state} = Handler.connection(:up, handler(subscribe_window: @window))
    assert {%{after_subscribe: false}, state} = message(after_window(state))

    {:ok, state} = Handler.subscription(:up, "example/scale/+/reading", state)
    assert {%{after_subscribe: true}, state} = message(state)

    assert {%{after_subscribe: false}, state} = message(after_window(state))

    # Leaving a filter brings no copies.
    {:ok, state} = Handler.subscription(:down, "example/scale/+/reading", state)
    assert {%{after_subscribe: false}, _state} = message(state)
  end

  test "a message that comes before the connection is known to be up is marked" do
    assert {%{after_subscribe: true}, _state} = message(handler())
  end
end
