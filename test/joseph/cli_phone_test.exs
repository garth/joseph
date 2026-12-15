defmodule Joseph.CLIPhoneTest do
  @moduledoc """
  What `joseph phone adb-address` and `adb-connect` do with the server's
  answer, with a script standing in for `adb` (`JOSEPH_ADB`).
  """

  use ExUnit.Case

  import ExUnit.CaptureIO

  alias Joseph.CLI

  @target "100.64.0.5:38605"
  @fresh %{"fresh" => true, "connected" => true, "at" => "2026-12-15T03:51:42.000000Z"}

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-cli-phone-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    before = System.get_env("JOSEPH_ADB")

    on_exit(fn ->
      File.rm_rf!(dir)
      if before, do: System.put_env("JOSEPH_ADB", before), else: System.delete_env("JOSEPH_ADB")
    end)

    %{dir: dir}
  end

  # A program that stands in for adb: it records its arguments and runs
  # `body`.
  defp adb(dir, body) do
    path = Path.join(dir, "adb")
    File.write!(path, "#!/bin/sh\necho \"$@\" > #{dir}/args\n#{body}\n")
    File.chmod!(path, 0o755)
    System.put_env("JOSEPH_ADB", path)
    path
  end

  # Runs the command, with what it printed and its exit status.
  defp run(action, info \\ @fresh) do
    parent = self()

    out =
      capture_io(fn ->
        err =
          capture_io(:stderr, fn -> send(parent, {:status, CLI.adb(action, @target, info)}) end)

        send(parent, {:err, err})
      end)

    assert_received {:status, status}
    assert_received {:err, err}
    {status, out, err}
  end

  test "adb-address prints the address and nothing else" do
    assert {0, @target <> "\n", ""} = run("adb-address")
  end

  test "adb-address says on standard error when the address is the phone's last word" do
    stale = %{@fresh | "fresh" => false, "connected" => false}
    assert {0, @target <> "\n", err} = run("adb-address", stale)
    assert err =~ "is not connected to Joseph"
    assert err =~ "03:51:42 UTC on 15 December 2026"

    silent = %{@fresh | "fresh" => false}
    assert {0, _out, err} = run("adb-address", silent)
    assert err =~ "did not answer"
  end

  test "adb-connect runs adb connect with the address, and succeeds when adb connected", %{
    dir: dir
  } do
    adb(dir, ~s(echo "connected to $2"))
    assert {0, "connected to #{@target}\n", ""} = run("adb-connect")
    assert File.read!(Path.join(dir, "args")) == "connect #{@target}\n"

    adb(dir, ~s(echo "already connected to $2"))
    assert {0, "already connected to " <> _, ""} = run("adb-connect")
  end

  test "adb-connect fails when adb says it failed, though adb exits 0", %{dir: dir} do
    adb(dir, ~s(echo "failed to connect to $2"))
    assert {1, "failed to connect to #{@target}\n", ""} = run("adb-connect")

    adb(dir, ~s(echo "cannot connect to $2: Connection refused"; exit 0))
    assert {1, _out, ""} = run("adb-connect")
  end

  test "adb-connect fails when adb exits with an error, whatever it says", %{dir: dir} do
    adb(dir, ~s(echo "connected to $2"; exit 3))
    assert {1, _out, ""} = run("adb-connect")
  end

  test "adb-connect runs the adb the server names when none is named here", %{dir: dir} do
    path = adb(dir, ~s(echo "connected to $2"))
    System.delete_env("JOSEPH_ADB")

    assert {0, "connected to #{@target}\n", ""} =
             run("adb-connect", Map.put(@fresh, "adb", path))

    assert File.read!(Path.join(dir, "args")) == "connect #{@target}\n"
  end

  test "adb-connect says so when there is no adb to run" do
    System.put_env("JOSEPH_ADB", "/nonexistent/adb")
    assert {1, "", err} = run("adb-connect")
    assert err =~ "adb could not be run"
  end

  @tag timeout: 60_000
  test "adb-connect gives up on an adb that does not answer", %{dir: dir} do
    adb(dir, "sleep 60")
    before = Application.get_env(:joseph, :adb_timeout)
    Application.put_env(:joseph, :adb_timeout, 300)

    on_exit(fn ->
      if before,
        do: Application.put_env(:joseph, :adb_timeout, before),
        else: Application.delete_env(:joseph, :adb_timeout)
    end)

    started = System.monotonic_time(:millisecond)
    assert {1, "", err} = run("adb-connect")
    assert err =~ "adb did not answer"
    assert System.monotonic_time(:millisecond) - started < 10_000
  end
end
