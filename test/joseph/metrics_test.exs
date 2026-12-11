defmodule Joseph.MetricsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  setup do
    events = [[:joseph, :sessions], [:joseph, :inputs], [:joseph, :processes]]
    id = "metrics-test-#{System.unique_integer()}"
    parent = self()

    :telemetry.attach_many(
      id,
      events,
      fn event, measurements, metadata, _ ->
        send(parent, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "counts sessions by status, queued inputs and processes" do
    create_session(%{harness: "claude-code", name: "counted"})

    Joseph.Metrics.measure()

    assert_received {:telemetry, [:joseph, :sessions], %{count: count}, %{status: "queued"}}
    assert count >= 1
    refute_received {:telemetry, [:joseph, :sessions], _, %{status: "archived"}}
    assert_received {:telemetry, [:joseph, :inputs], %{queued: queued}, _}
    assert is_integer(queued)

    assert_received {:telemetry, [:joseph, :processes],
                     %{sessions: _, terminals: _, session_mailbox_max: _, dispatcher_mailbox: _},
                     _}
  end
end
