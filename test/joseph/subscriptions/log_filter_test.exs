defmodule Joseph.Subscriptions.LogFilterTest do
  # The filter is a primary :logger filter, global to the node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  require Logger

  alias Joseph.Subscriptions.LogFilter

  # inspect/1 and Erlang's ~p both change this password: they escape the
  # quote, the backslash and the #{.
  @password ~S|pw"x\y#{z}-2345|

  setup do
    LogFilter.hide(@password)
    on_exit(&LogFilter.forget/0)
  end

  defp installed? do
    :joseph_mqtt_password in Enum.map(:logger.get_primary_config().filters, &elem(&1, 0))
  end

  defp refute_password(log) do
    for form <- LogFilter.forms(@password), do: refute(log =~ form, "found #{form} in:\n#{log}")
  end

  test "the password's escaped forms are among those it looks for" do
    forms = LogFilter.forms(@password)
    assert @password in forms
    assert ~S|pw\"x\\y\#{z}-2345| in forms
    assert ~S|pw\"x\\y#{z}-2345| in forms
  end

  test "text that is not valid Unicode is withheld, and the filter stays" do
    log =
      capture_log(fn ->
        Logger.warning(["chardata ", [0x110000]])
        Logger.warning("after: " <> @password)
      end)

    assert installed?()
    assert log =~ "withheld"
    assert log =~ "after: [MQTT password]"
    refute_password(log)
  end

  test "a GenServer that crashes holding the password is still reported, without it" do
    # Elixir's translator prints a crashed process's state only at debug.
    level = Logger.level()
    Logger.configure(level: :debug)
    # `Joseph.CrashLog` would leave the state out before this filter saw it.
    :ok = :logger.remove_primary_filter(:joseph_crash_log)

    on_exit(fn ->
      Logger.configure(level: level)
      Joseph.CrashLog.install()
    end)

    log =
      capture_log(fn ->
        state = %{connect: %{password: @password, charlist: String.to_charlist(@password)}}
        {:ok, pid} = Agent.start(fn -> state end)
        ref = Process.monitor(pid)
        Agent.cast(pid, fn _state -> raise "boom" end)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}
        # The report is written by the crashing process; let it reach the log.
        Process.sleep(50)
      end)

    # Elixir's translator still prints the report as usual.
    assert log =~ "terminating"
    assert log =~ "State: %{connect:"
    assert log =~ "[MQTT password]"
    refute_password(log)
  end

  test "a format and its arguments are checked" do
    log =
      capture_log(fn ->
        :logger.warning(~c"state ~p", [%{password: @password}])
        :logger.warning(~c"state ~s", [@password])
      end)

    assert log =~ "[MQTT password]"
    refute_password(log)
  end

  test "a report below error is checked" do
    log = capture_log(fn -> :logger.warning(%{state: %{password: @password}}) end)

    assert log =~ "[MQTT password]"
    refute_password(log)
  end

  test "text that holds the password as inspect prints it is checked" do
    log = capture_log(fn -> Logger.error("state: #{inspect(%{password: @password})}") end)

    assert log =~ "[MQTT password]"
    refute_password(log)
  end

  test "an event without the password is let through as it is" do
    log = capture_log(fn -> :logger.warning(%{state: %{user: "joseph"}}) end)
    assert log =~ "joseph"
    refute log =~ "[MQTT password]"
  end
end
