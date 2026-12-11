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

  test "survives with no repo and no supervisors" do
    Application.stop(:joseph)
    on_exit(fn -> Application.ensure_all_started(:joseph) end)

    assert Process.whereis(Joseph.Repo) == nil
    assert Process.whereis(Joseph.Sessions.Supervisor) == nil
    assert Joseph.Metrics.measure() == :ok
  end

  test "the poller keeps its measurement after start-up" do
    {:ok, poller} =
      :telemetry_poller.start_link(
        measurements: [{Joseph.Metrics, :measure, []}],
        period: 50,
        init_delay: 0
      )

    Process.sleep(200)
    assert [{Joseph.Metrics, :measure, []}] = :telemetry_poller.list_measurements(poller)
  end
end
