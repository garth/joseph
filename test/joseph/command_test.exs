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

  test "stops a program that ignores TERM", %{tmp_dir: dir} do
    pids = Path.join(dir, "pids")
    script = "trap '' TERM; echo $$ > #{pids}; while :; do sleep 0.1; done"

    assert :timeout = Command.run("sh", ["-c", script], timeout: 200)
    [shell] = pids |> File.read!() |> String.split() |> Enum.map(&String.to_integer/1)
    assert gone?(shell)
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
