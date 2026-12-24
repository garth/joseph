defmodule Joseph.CrashLogTest do
  # The filter is a primary :logger filter, global to the node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  require Logger

  alias Joseph.CrashLog

  @secret "Authorization: Bearer a-token-no-log-may-hold"

  # Elixir's translator prints the most at debug.
  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  defp installed? do
    :joseph_crash_log in Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
  end

  # Runs `fun`, which returns the process that is to crash, and gives the log.
  defp log_of_crash(fun) do
    log =
      capture_log(fn ->
        ref = Process.monitor(fun.())
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000
        # The emulator's own reports are sent after the process is gone.
        Process.sleep(50)
      end)

    refute log =~ "a-token-no-log-may-hold", log
    refute log =~ "withheld", log
    assert installed?()
    log
  end

  test "is installed when the server starts" do
    assert installed?()
  end

  test "a GenServer's report has no message, state or reason with data in it" do
    log =
      log_of_crash(fn ->
        {:ok, pid} = Agent.start(fn -> %{token: @secret} end)
        Agent.cast(pid, fn _state -> raise "bad line: " <> @secret end)
        pid
      end)

    assert log =~ "GenServer"
    assert log =~ "terminating"
    assert log =~ "RuntimeError"
    assert log =~ "crash_log_test.exs"
  end

  test "a call that times out does not print the message it sent" do
    {:ok, busy} = Agent.start(fn -> nil end)
    :sys.suspend(busy)
    on_exit(fn -> Process.exit(busy, :kill) end)

    log =
      log_of_crash(fn ->
        {:ok, pid} = Agent.start(fn -> @secret end)
        Agent.cast(pid, fn state -> GenServer.call(busy, {:line, state}, 10) end)
        pid
      end)

    assert log =~ "a call to GenServer.call/3 timed out"
  end

  test "the arguments of a function with no matching clause are counted" do
    log =
      log_of_crash(fn ->
        {:ok, pid} = Agent.start(fn -> @secret end)
        Agent.cast(pid, fn state -> apply(Joseph.Failure, :name, [state, state, state]) end)
        pid
      end)

    assert log =~ "Joseph.Failure.name/3"
  end

  test "a gen_statem" do
    log =
      log_of_crash(fn ->
        {:ok, pid} = :gen_statem.start(Joseph.CrashingStatem, @secret, [])
        :gen_statem.cast(pid, {:line, @secret})
        pid
      end)

    assert log =~ ":gen_statem"
    assert log =~ "terminating"
  end

  test "a task, and a task under a supervisor" do
    crash = fn secret -> raise "bad line: " <> secret end

    log =
      log_of_crash(fn ->
        {:ok, pid} = Task.start(fn -> crash.(@secret) end)
        pid
      end)

    assert log =~ "Task"
    assert log =~ "terminating"

    supervisor = start_supervised!(Task.Supervisor)

    log =
      log_of_crash(fn ->
        {:ok, pid} = Task.Supervisor.start_child(supervisor, Kernel, :raise_it, [@secret])
        pid
      end)

    assert log =~ "UndefinedFunctionError" or log =~ ":undef"
  end

  test "a plain process, for which the emulator writes the report" do
    for crash <- [fn -> raise @secret end, fn -> exit({:bad, @secret}) end] do
      # An exit of a plain process is not reported at all.
      log_of_crash(fn -> spawn(crash) end)
    end

    log = log_of_crash(fn -> spawn(fn -> raise @secret end) end)
    assert log =~ "terminating"
    assert log =~ "RuntimeError"
  end

  test "an event with a crash_reason, as Bandit and DBConnection log theirs" do
    log =
      capture_log(fn ->
        try do
          raise "bad request: " <> @secret
        rescue
          error ->
            Logger.error(Exception.format(:error, error, __STACKTRACE__),
              domain: [:bandit],
              crash_reason: {error, __STACKTRACE__}
            )
        end
      end)

    assert log =~ "An error was caught"
    assert log =~ "RuntimeError"
    assert log =~ "crash_log_test.exs"
    refute log =~ "a-token-no-log-may-hold"
  end

  defmodule Raises do
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      raise "bad request: #{body} #{inspect(conn.req_headers)} #{conn.request_path}"
    end
  end

  test "a request that crashes the web server's process" do
    server =
      start_supervised!({Bandit, plug: Raises, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    log =
      capture_log(fn ->
        response =
          Req.post!("http://127.0.0.1:#{port}/login/link/a-token-no-log-may-hold",
            body: "a-token-no-log-may-hold",
            headers: [authorization: "Bearer a-token-no-log-may-hold"],
            retry: false
          )

        assert response.status == 500
        Process.sleep(50)
      end)

    assert log =~ "An error was caught"
    assert log =~ "RuntimeError"
    refute log =~ "a-token-no-log-may-hold"
  end

  test "the reports of supervisors and proc_lib, which the log leaves out, are cleared too" do
    offender = [pid: self(), id: Worker, mfargs: {Worker, :start_link, [@secret]}]

    crashed = [
      initial_call: {Worker, :init, [@secret]},
      pid: self(),
      error_info: {:error, %RuntimeError{message: @secret}, [{Worker, :run, [@secret], []}]},
      messages: [@secret],
      dictionary: [token: @secret]
    ]

    for report <- [
          %{
            label: {:supervisor, :child_terminated},
            report: [errorContext: :child_terminated, reason: {:bad, @secret}, offender: offender]
          },
          %{label: {:proc_lib, :crash}, report: [crashed, []]},
          %{
            label: {:application_controller, :exit},
            report: [application: :joseph, exited: {{:bad, @secret}, {Worker, :start, []}}]
          },
          %{label: {:gen_event, :terminate}, handler: {Worker, 1}, name: Worker, reason: @secret}
        ] do
      event = %{level: :error, msg: {:report, report}, meta: %{domain: [:otp, :sasl]}}
      assert %{msg: {:string, text}, meta: %{domain: [:otp, :sasl]}} = CrashLog.filter(event, [])
      text = IO.chardata_to_string(text)
      refute text =~ "a-token"
      refute text =~ "withheld"
    end
  end

  defmodule CannotListen do
    use Supervisor
    def start_link(socket), do: Supervisor.start_link(__MODULE__, socket)

    @impl true
    def init(socket),
      do: Supervisor.init([{Joseph.MCP.Server, socket: socket}], strategy: :one_for_one)
  end

  test "an application that cannot start names the child and the reason" do
    Process.flag(:trap_exit, true)
    capture_log(fn -> send(self(), CannotListen.start_link("/nope/a-token/mcp.sock")) end)
    assert_received {:error, reason}

    report = %{
      label: {:application_controller, :exit},
      report: [
        application: :joseph,
        exited: {reason, {Joseph.Application, :start, [:normal, []]}}
      ]
    }

    event = %{level: :error, msg: {:report, report}, meta: %{}}
    assert %{msg: {:string, text}} = CrashLog.filter(event, [])
    text = IO.chardata_to_string(text)
    assert text =~ "Joseph.MCP.Server did not start: "
    assert text =~ "{:mcp_socket, …, :e"
    refute text =~ "a-token"
  end

  test "a telemetry handler that fails is named, without what it was given" do
    id = {__MODULE__, "a handler"}
    event = [:crash_log_test, :event]
    on_exit(fn -> :telemetry.detach(id) end)

    for fail <- [
          fn conn -> apply(Joseph.Failure, :name, [conn, conn]) end,
          fn conn -> exit({:bad, conn}) end,
          fn conn -> throw(conn) end
        ] do
      :ok = :telemetry.attach(id, event, &__MODULE__.fail/4, fail)
      log = capture_log(fn -> :telemetry.execute(event, %{}, %{conn: @secret}) end)

      assert log =~
               "Telemetry handler Joseph.CrashLogTest has failed and has been detached"

      assert log =~ "crash_log_test.exs"
      refute log =~ "a-token-no-log-may-hold"
      refute log =~ "withheld"
    end
  end

  def fail(_event, _measurements, %{conn: conn}, fail), do: fail.(conn)

  test "a message a supervisor did not expect is not printed" do
    {:ok, plain} = Supervisor.start_link([], strategy: :one_for_one, name: __MODULE__.Plain)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    log =
      capture_log(fn ->
        for pid <- [plain, dynamic] do
          send(pid, {:hello, @secret})
          Supervisor.count_children(pid)
        end
      end)

    assert log =~ "Supervisor Joseph.CrashLogTest.Plain received a message it did not expect"
    assert log =~ "DynamicSupervisor #{inspect(dynamic)} received a message it did not expect"
    refute log =~ "a-token-no-log-may-hold"
  end

  test "a report it cannot read is withheld, and the filter stays" do
    log =
      capture_log(fn ->
        :logger.error(%{label: {:gen_server, :terminate}, odd: @secret})
        Logger.error("after")
      end)

    assert log =~ "withheld"
    assert log =~ "after"
    refute log =~ "a-token"
    assert installed?()
  end

  test "an ordinary line is let through as it is" do
    assert capture_log(fn -> Logger.error("the disk is full") end) =~ "the disk is full"
  end
end
