defmodule Joseph.Auth.ThrottleTest do
  # Each test has a throttle of its own, so these need no database and can
  # run beside other tests.
  use ExUnit.Case, async: true

  alias Joseph.Auth.Throttle

  # Each throttle reads a clock of the test's own, in milliseconds, which
  # `at/2` sets.
  setup do
    name = :"throttle_test_#{System.unique_integer([:positive])}"
    clock = start_supervised!({Agent, fn -> 0 end})
    start_supervised!({Throttle, name: name, clock: fn -> Agent.get(clock, & &1) end})
    on_exit(fn -> :persistent_term.erase({Throttle, name}) end)
    %{opts: [server: name], name: name, clock: clock}
  end

  defp at(clock, seconds), do: Agent.update(clock, fn _ -> seconds * 1000 end)

  defp reserve!(opts) do
    assert {:ok, ticket} = Throttle.reserve(opts)
    ticket
  end

  defp wrong(opts), do: opts |> reserve!() |> Throttle.finished(opts)

  describe "reserving" do
    test "many tries at once get no more tickets than the limit", %{opts: opts} do
      results =
        1..50
        |> Task.async_stream(
          fn _ ->
            result = Throttle.reserve(opts)
            # The time a password takes to check, while the others arrive.
            Process.sleep(50)
            with {:ok, ticket} <- result, do: Throttle.finished(ticket, opts)
            result
          end,
          max_concurrency: 50,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 5
      assert Enum.count(results, &(&1 == {:wait, 30})) == 45
    end

    test "a ticket counts as a wrong guess as soon as it is taken", %{opts: opts} do
      for _ <- 1..5, do: reserve!(opts)
      assert Throttle.reserve(opts) == {:wait, 30}
      assert %{failures: 5, pending: 5} = Throttle.state(opts)
    end
  end

  describe "the wait" do
    test "starts at the fifth wrong guess and doubles with each further one, up to an hour",
         %{opts: opts, clock: clock} do
      for _ <- 1..4, do: wrong(opts)
      assert {:ok, _} = Throttle.reserve(opts)
      assert Throttle.reserve(opts) == {:wait, 30}

      at(clock, 29)
      assert Throttle.reserve(opts) == {:wait, 1}

      at(clock, 30)
      assert {:ok, _} = Throttle.reserve(opts)
      assert Throttle.reserve(opts) == {:wait, 60}

      for n <- 1..40 do
        at(clock, n * 3600)
        assert {:ok, _} = Throttle.reserve(opts)
      end

      assert Throttle.reserve(opts) == {:wait, 3600}
      at(clock, 40 * 3600 + 3599)
      assert Throttle.reserve(opts) == {:wait, 1}
    end

    test "is timed on the throttle's own clock, not the caller's", %{opts: opts, clock: clock} do
      for _ <- 1..5, do: wrong(opts)
      # The wall clock moves on an hour; the throttle's clock does not.
      at(clock, 0)

      assert Throttle.reserve(Keyword.put(opts, :now, DateTime.add(DateTime.utc_now(), 3600))) ==
               {:wait, 30}

      assert %{until: 30_000} = Throttle.state(opts)
    end

    test "a wrong guess gives nothing back", %{opts: opts} do
      for _ <- 1..5, do: wrong(opts)
      assert %{failures: 5, pending: 0} = Throttle.state(opts)
      assert Throttle.reserve(opts) == {:wait, 30}
    end
  end

  describe "a right guess" do
    test "clears the count and the wait", %{opts: opts} do
      for _ <- 1..4, do: wrong(opts)
      ticket = reserve!(opts)
      assert Throttle.reserve(opts) == {:wait, 30}

      Throttle.succeeded(ticket, opts)
      assert %{failures: 0, until: nil, pending: 0} = Throttle.state(opts)
      assert {:ok, _} = Throttle.reserve(opts)
    end

    test "does not forgive guesses still being checked", %{opts: opts} do
      mine = reserve!(opts)
      theirs = for _ <- 1..3, do: reserve!(opts)

      Throttle.succeeded(mine, opts)
      assert %{failures: 3, pending: 3} = Throttle.state(opts)

      for ticket <- theirs, do: Throttle.finished(ticket, opts)
      assert %{failures: 3, pending: 0} = Throttle.state(opts)
    end

    # Review of pull request #96, finding 3: an unknown ticket used to
    # clear the count, which forgave every guess the throttle could not see.
    test "with a ticket the throttle does not hold changes nothing", %{opts: opts} do
      for _ <- 1..3, do: wrong(opts)
      theirs = reserve!(opts)

      Throttle.succeeded(make_ref(), opts)
      assert %{failures: 4, pending: 1} = Throttle.state(opts)

      # A ticket that has already ended is unknown as well.
      mine = reserve!(opts)
      Throttle.finished(mine, opts)
      Throttle.succeeded(mine, opts)
      assert %{failures: 5, pending: 1} = Throttle.state(opts)
      assert Throttle.reserve(opts) == {:wait, 30}

      Throttle.finished(theirs, opts)
      assert %{failures: 5, pending: 0} = Throttle.state(opts)
    end
  end

  describe "failures along the way" do
    test "a caller that dies before saying how its try ended stays counted", %{opts: opts} do
      parent = self()

      pid =
        spawn(fn ->
          {:ok, _ticket} = Throttle.reserve(opts)
          send(parent, :reserved)
          Process.sleep(:infinity)
        end)

      assert_receive :reserved
      assert %{failures: 1, pending: 1} = Throttle.state(opts)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert %{failures: 1, pending: 0} = Throttle.state(opts)
    end

    test "a crash of the throttle keeps the count and the wait",
         %{opts: opts, name: name, clock: clock} do
      for _ <- 1..5, do: wrong(opts)
      at(clock, 30)
      ticket = reserve!(opts)

      crash(name)

      # The try that was in flight at the crash is still known.
      assert %{failures: 6, pending: 1} = Throttle.state(opts)
      at(clock, 31)
      assert Throttle.reserve(opts) == {:wait, 59}

      assert Throttle.finished(ticket, opts) == :ok
      assert %{failures: 6, pending: 0} = Throttle.state(opts)
    end

    test "after a crash, a right guess does not forgive the guesses in flight at the crash",
         %{opts: opts, name: name} do
      theirs = for _ <- 1..3, do: reserve!(opts)
      crash(name)

      mine = reserve!(opts)
      Throttle.succeeded(mine, opts)
      assert %{failures: 3, pending: 3} = Throttle.state(opts)

      for ticket <- theirs, do: Throttle.finished(ticket, opts)
      assert %{failures: 3, pending: 0} = Throttle.state(opts)
    end

    test "after a crash, a try in flight at the crash can still succeed",
         %{opts: opts, name: name} do
      for _ <- 1..2, do: wrong(opts)
      mine = reserve!(opts)
      crash(name)

      Throttle.succeeded(mine, opts)
      assert %{failures: 0, until: nil, pending: 0} = Throttle.state(opts)
    end

    test "after a crash, a caller that died meanwhile is no longer in flight",
         %{opts: opts, name: name} do
      parent = self()

      pid =
        spawn(fn ->
          {:ok, _ticket} = Throttle.reserve(opts)
          send(parent, :reserved)
          receive do: (:stop -> :ok)
        end)

      assert_receive :reserved
      :sys.suspend(name)
      ref = Process.monitor(pid)
      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      crash(name)

      assert %{failures: 1, pending: 0} = Throttle.state(opts)
    end

    # Review of pull request #96, finding 4.
    test "a throttle that does not answer in time refuses the try and keeps no ticket",
         %{opts: opts, name: name} do
      :sys.suspend(name)
      assert Throttle.reserve(Keyword.put(opts, :timeout, 50)) == {:error, :unavailable}
      :sys.resume(name)

      # The throttle handed the ticket out after the caller stopped waiting.
      # It is counted, which fails closed, and given back, so that it does
      # not stay in flight for as long as the caller lives.
      assert %{failures: 1, pending: 0} = Throttle.state(opts)
    end

    test "a throttle that is not running refuses the try" do
      opts = [server: :"no_such_throttle_#{System.unique_integer([:positive])}"]
      assert Throttle.reserve(opts) == {:error, :unavailable}
    end

    test "ending a try while the throttle is down does not crash the caller" do
      opts = [server: :"no_such_throttle_#{System.unique_integer([:positive])}"]
      assert Throttle.finished(make_ref(), opts) == :ok
      assert Throttle.succeeded(make_ref(), opts) == :ok
    end
  end

  test "reset clears the count", %{opts: opts} do
    for _ <- 1..5, do: wrong(opts)
    Throttle.reset(opts)
    assert %{failures: 0, until: nil} = Throttle.state(opts)
    assert {:ok, _} = Throttle.reserve(opts)
  end

  defp crash(name) do
    old = Process.whereis(name)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}
    assert wait_for_restart(name, old) != old
  end

  defp wait_for_restart(name, old, tries \\ 100) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ when tries > 0 ->
        Process.sleep(10)
        wait_for_restart(name, old, tries - 1)

      _ ->
        flunk("the throttle was not restarted")
    end
  end
end
