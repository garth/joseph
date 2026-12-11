defmodule JosephWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      # Telemetry poller will execute the given period measurements
      # every 10_000ms. Learn more here: https://hexdocs.pm/telemetry_metrics
      # The first round waits, so the repo and the supervisors that
      # Joseph.Metrics reads are up.
      {:telemetry_poller,
       measurements: periodic_measurements(), period: 10_000, init_delay: 5_000}
      # Add reporters as children of your supervision tree.
      # {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("joseph.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("joseph.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("joseph.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("joseph.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("joseph.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),
      summary("joseph.repo.query.total_time",
        name: "joseph.repo.query.total_time_by_table",
        event_name: [:joseph, :repo, :query],
        measurement: :total_time,
        tags: [:source],
        unit: {:native, :millisecond},
        description: "Query time by table"
      ),

      # Sessions and their queues (Joseph.Metrics)
      last_value("joseph.sessions.count",
        tags: [:status],
        description: "Sessions in each status, archived ones left out"
      ),
      last_value("joseph.inputs.queued", description: "Inputs waiting in session queues"),
      last_value("joseph.processes.sessions", description: "Session processes running"),
      last_value("joseph.processes.terminals", description: "Terminal processes running"),
      last_value("joseph.processes.session_mailbox_max",
        description: "The longest message queue of a session process"
      ),
      last_value("joseph.processes.dispatcher_mailbox",
        description: "Messages waiting for the dispatcher"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ]
  end

  defp periodic_measurements do
    [
      {Joseph.Metrics, :measure, []}
    ]
  end
end
