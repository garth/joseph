defmodule Joseph.Dictation.GPUTest do
  use ExUnit.Case, async: false

  alias Joseph.Dictation.GPU

  # A job that waits for the test to let it go, and says when it starts.
  defp held(name) do
    test = self()

    fn ->
      send(test, {:started, name, self()})

      receive do
        :go -> name
      end
    end
  end

  defp started(name) do
    assert_receive {:started, ^name, pid}, 1000
    pid
  end

  defp submit(kind, fun), do: Task.async(fn -> GPU.run(kind, fun) end)

  test "runs one job at a time, a final pass before a check that came first" do
    first = submit(:check, held(:first))
    first_pid = started(:first)

    check = submit(:check, held(:check))
    wait_for(%{check: 1})
    final = submit(:final, held(:final))
    wait_for(%{check: 1, final: 1})

    refute_received {:started, _, _}
    send(first_pid, :go)
    assert Task.await(first) == :first

    send(started(:final), :go)
    assert Task.await(final) == :final
    send(started(:check), :go)
    assert Task.await(check) == :check
  end

  test "the checks that run or wait give way to a quick question, and a final pass does not" do
    running = submit(:check, held(:running))
    started(:running)
    waiting = submit(:check, held(:waiting))
    wait_for(%{check: 1})

    quick = submit(:quick, held(:quick))
    assert Task.await(running) == {:error, :busy}
    assert Task.await(waiting) == {:error, :busy}
    quick_pid = started(:quick)

    # A check that comes later waits for its turn.
    check = submit(:check, held(:check))
    wait_for(%{check: 1})
    send(quick_pid, :go)
    assert Task.await(quick) == :quick
    send(started(:check), :go)
    assert Task.await(check) == :check

    final = submit(:final, held(:final))
    final_pid = started(:final)
    quick = submit(:quick, held(:quick))
    wait_for(%{quick: 1})
    send(final_pid, :go)
    assert Task.await(final) == :final
    send(started(:quick), :go)
    assert Task.await(quick) == :quick
  end

  test "an interim pass is refused rather than queued while the GPU is busy" do
    first = submit(:final, held(:first))
    pid = started(:first)

    assert GPU.run(:interim, fn -> :never end) == {:error, :busy}

    send(pid, :go)
    assert Task.await(first) == :first
    assert GPU.run(:interim, fn -> :now end) == :now
  end

  test "a final pass that comes during a live pass waits for it, and no other live pass starts" do
    live = submit(:interim, held(:live))
    live_pid = started(:live)

    final = submit(:final, held(:final))
    wait_for(%{final: 1})
    assert GPU.run(:interim, fn -> :never end) == {:error, :busy}

    send(live_pid, :go)
    assert Task.await(live) == :live
    send(started(:final), :go)
    assert Task.await(final) == :final
  end

  test "a live pass whose caller is stopped gives the GPU to a final pass at once" do
    live = held(:live)
    caller = spawn(fn -> GPU.run(:interim, live) end)
    started(:live)
    final = submit(:final, held(:final))
    wait_for(%{final: 1})

    Process.exit(caller, :kill)
    send(started(:final), :go)
    assert Task.await(final) == :final
  end

  test "a running job stops when its caller goes, and the next one starts" do
    orphan = held(:orphan)
    caller = spawn(fn -> GPU.run(:final, orphan) end)
    job = started(:orphan)
    ref = Process.monitor(job)
    next = submit(:final, held(:next))
    wait_for(%{final: 1})

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^job, _reason}
    send(started(:next), :go)
    assert Task.await(next) == :next
  end

  @tag :capture_log
  test "a job that crashes fails alone" do
    assert GPU.run(:final, fn -> raise "driver fault" end) == {:error, :engine_failed}
    assert GPU.run(:final, fn -> :next end) == :next
  end

  defp wait_for(waiting, tries \\ 100) do
    case GPU.status() do
      %{waiting: ^waiting} -> :ok
      _ when tries > 0 -> Process.sleep(5) && wait_for(waiting, tries - 1)
      status -> flunk("queue is #{inspect(status)}")
    end
  end
end
