defmodule Joseph.CommandTest do
  use ExUnit.Case, async: true

  alias Joseph.Command

  @moduletag :tmp_dir

  test "gives the output and exit status of a program that ends in time" do
    assert {"hello\n", 0} = Command.run("echo", ["hello"], timeout: 5_000)
    assert {"", 3} = Command.run("sh", ["-c", "exit 3"], timeout: 5_000)
  end

  test "passes the options System.cmd takes", %{tmp_dir: dir} do
    assert {out, 0} =
             Command.run("sh", ["-c", "pwd; echo $GREETING >&2"],
               cd: dir,
               env: [{"GREETING", "hi"}],
               stderr_to_stdout: true,
               timeout: 5_000
             )

    assert out =~ dir
    assert out =~ "hi"
  end

  # The ID of the group to kill comes down the output's pipe, and no
  # file in the temporary folder, which other programs can write, holds it.
  test "writes nothing in the temporary folder" do
    script = ~s(ls -A "$1" | grep -c '^joseph-command-' || true)
    assert {"0\n", 0} = Command.run("sh", ["-c", script, "sh", System.tmp_dir!()], timeout: 5_000)
  end

  test "keeps an output that looks like a process ID" do
    assert {"123\n456\n", 0} = Command.run("printf", ["123\\n456\\n"], timeout: 5_000)
    assert {"", 0} = Command.run("true", [], timeout: 5_000)
  end

  test "raises as System.cmd does when there is no such program" do
    assert_raise ErlangError, fn ->
      Command.run("no-such-program-#{System.unique_integer([:positive])}", [], timeout: 1_000)
    end
  end

  test "a program that exits 124 by itself is not taken for a timeout" do
    assert {"", 124} = Command.run("sh", ["-c", "exit 124"], timeout: 5_000)
  end

  test "stops a program at the limit and leaves nothing of it running", %{tmp_dir: dir} do
    pids = Path.join(dir, "pids")

    # A wrapper shell that starts a child and waits for it, as git does
    # with ssh.
    script = "echo $$ > #{pids}; sleep 30 & echo $! >> #{pids}; wait"

    started = System.monotonic_time(:millisecond)
    assert :timeout = Command.run("sh", ["-c", script], timeout: 300)
    assert System.monotonic_time(:millisecond) - started < 5_000

    [shell, child] = pids |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)

    assert gone?(shell)
    assert gone?(child)
  end

  @tag :capture_log
  test "keeps no more output than the limit, and stops a program that writes more",
       %{tmp_dir: dir} do
    pids = Path.join(dir, "pids")
    # Ignores the pipe closing, as a program that means to fill the
    # server's memory would.
    script =
      "trap '' PIPE TERM; echo $$ > #{pids}; while :; do echo xxxxxxxxxxxxxxx 2>/dev/null; done"

    assert {kept, 1} = Command.run("sh", ["-c", script], timeout: 30_000, max_output: 10_000)
    assert byte_size(kept) == 10_000
    [shell] = pids |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)
    assert gone?(shell)

    assert {"hello\n", 0} = Command.run("echo", ["hello"], timeout: 5_000, max_output: 6)
    assert {"hello", 1} = Command.run("echo", ["hello"], timeout: 5_000, max_output: 5)
  end

  test "stops a program that ignores TERM", %{tmp_dir: dir} do
    pids = Path.join(dir, "pids")
    script = "trap '' TERM; echo $$ > #{pids}; while :; do sleep 0.1; done"

    assert :timeout = Command.run("sh", ["-c", script], timeout: 200)
    [shell] = pids |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)
    assert gone?(shell)
  end

  test "kills a grandchild that ignores TERM", %{tmp_dir: dir} do
    pids = Path.join(dir, "pids")

    # `timeout` ends when its direct child does, so only a KILL sent to the
    # group afterwards can reach the grandchild.
    script = ~s(sh -c 'trap "" TERM; echo $$ > #{pids}; exec sleep 40' & wait)

    assert :timeout = Command.run("sh", ["-c", script], timeout: 500)
    assert wait_for_file(pids)
    [grandchild] = pids |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)
    assert gone?(grandchild)
  end

  # A process that left the group keeps the output's pipe open after the
  # program has gone, as a stopped tmux server does with a client's.
  test "stops waiting when something outside the group holds the output", %{tmp_dir: dir} do
    pid_file = Path.join(dir, "daemon")
    script = ~s(setsid sh -c 'echo $$ > #{pid_file}; exec sleep 60' & echo started)

    on_exit(fn ->
      with {:ok, text} <- File.read(pid_file), do: System.cmd("kill", [String.trim(text)])
    end)

    started = System.monotonic_time(:millisecond)
    assert :timeout = Command.run("sh", ["-c", script], timeout: 200)
    assert System.monotonic_time(:millisecond) - started < 15_000
  end

  test "leaves no file behind", %{tmp_dir: dir} do
    before =
      File.ls!(System.tmp_dir!()) |> Enum.filter(&String.starts_with?(&1, "joseph-command-"))

    assert :timeout = Command.run("sleep", ["30"], cd: dir, timeout: 200)
    assert {"", 0} = Command.run("true", [], timeout: 2_000)

    after_ =
      File.ls!(System.tmp_dir!()) |> Enum.filter(&String.starts_with?(&1, "joseph-command-"))

    assert after_ -- before == []
  end

  describe "without timeout" do
    test "the wait ends at the limit" do
      assert {"hi\n", 0} = Command.run("echo", ["hi"], guard: false, timeout: 5_000)
      assert {"", 2} = Command.run("sh", ["-c", "exit 2"], guard: false, timeout: 5_000)

      started = System.monotonic_time(:millisecond)
      assert :timeout = Command.run("sleep", ["2"], guard: false, timeout: 200)
      assert System.monotonic_time(:millisecond) - started < 1_500
    end

    test "a program that is not there raises in the caller, which stays up" do
      Process.flag(:trap_exit, true)

      assert_raise ErlangError, fn ->
        Command.run("no-such-program-#{System.unique_integer([:positive])}", [],
          guard: false,
          timeout: 1_000
        )
      end

      refute_received {:EXIT, _, {:shutdown, _}}
      refute_received {:EXIT, _, :killed}
    end
  end

  defp wait_for_file(path, tries \\ 40) do
    cond do
      File.exists?(path) and File.read!(path) != "" -> true
      tries == 0 -> false
      true -> Process.sleep(50) && wait_for_file(path, tries - 1)
    end
  end

  # Whether the process has ended, waiting a little for it: a process that
  # has ended but not been reaped yet counts as ended.
  defp gone?(pid, tries \\ 40) do
    cond do
      not alive?(pid) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && gone?(pid, tries - 1)
    end
  end

  defp alive?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not (stat |> String.split(") ") |> List.last() |> String.starts_with?("Z"))
      {:error, _} -> false
    end
  end
end
