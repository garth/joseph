defmodule Joseph.Auth.ThrottleTest do
  # Each test has a throttle of its own, so these need no database and can
  # run beside other tests.
  use ExUnit.Case, async: true

  alias Joseph.Auth.Throttle

  @now ~U[2026-12-09 10:00:00Z]

  setup do
    name = :"throttle_test_#{System.unique_integer([:positive])}"
    start_supervised!({Throttle, name: name})
    on_exit(fn -> :persistent_term.erase({Throttle, name}) end)
    %{opts: [server: name, now: @now], name: name}
  end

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
         %{opts: opts} do
      for _ <- 1..4, do: wrong(opts)
      assert {:ok, _} = Throttle.reserve(opts)
      assert Throttle.reserve(opts) == {:wait, 30}

      later = Keyword.put(opts, :now, DateTime.add(@now, 29))
      assert Throttle.reserve(later) == {:wait, 1}

      after_wait = Keyword.put(opts, :now, DateTime.add(@now, 30))
      assert {:ok, _} = Throttle.reserve(after_wait)
      assert Throttle.reserve(after_wait) == {:wait, 60}

      hours = for n <- 1..40, do: Keyword.put(opts, :now, DateTime.add(@now, n * 3600))
      for at <- hours, do: assert({:ok, _} = Throttle.reserve(at))

      last = List.last(hours)
      assert Throttle.reserve(last) == {:wait, 3600}

      assert Throttle.reserve(Keyword.put(last, :now, DateTime.add(last[:now], 3599))) ==
               {:wait, 1}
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

    test "with a ticket the throttle no longer knows still clears the count", %{opts: opts} do
      for _ <- 1..3, do: wrong(opts)
      Throttle.succeeded(make_ref(), opts)
      assert %{failures: 0} = Throttle.state(opts)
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

    test "a crash of the throttle keeps the count and the wait", %{opts: opts, name: name} do
      for _ <- 1..5, do: wrong(opts)
      ticket = reserve!(Keyword.put(opts, :now, DateTime.add(@now, 30)))
      old = Process.whereis(name)

      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}

      new = wait_for_restart(name, old)
      assert new != old

      assert %{failures: 6, pending: 0} = Throttle.state(opts)
      assert Throttle.reserve(Keyword.put(opts, :now, DateTime.add(@now, 31))) == {:wait, 59}

      # The try that was in flight at the crash ends against the new process.
      assert Throttle.finished(ticket, opts) == :ok
      assert %{failures: 6} = Throttle.state(opts)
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
