defmodule Joseph.Usage.CodexTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.Codex
  alias Joseph.Usage.Codex.AppServer

  @fixture "test/support/fixtures/usage/rate_limits.json"
  @now ~U[2026-12-11 12:00:00Z]

  describe "rate_limits/2" do
    test "reads the plan's windows, account, plan and whether it may be used" do
      answer = @fixture |> File.read!() |> Jason.decode!()

      assert {:ok, reading} = Codex.rate_limits(answer, @now)

      assert %{harness: "codex", source: "app_server", account: "codex-acct-1", plan: "Plus"} =
               reading

      assert reading.allowed == true
      assert reading.observed_at == @now

      assert [
               %{
                 window: "five_hour",
                 label: "5-hour",
                 percent: 42.0,
                 minutes: 300,
                 resets_at: five
               },
               %{window: "seven_day", label: "Weekly", percent: 17.0, minutes: 10_080}
             ] = reading.windows

      assert five == DateTime.from_unix!(1_797_024_751)
    end

    test "fails closed on anything malformed" do
      good = @fixture |> File.read!() |> Jason.decode!()

      bad = [
        %{},
        Map.put(good, "rateLimits", []),
        Map.put(good, "ordinaryUsageAllowed", "no"),
        Map.put(good, "accountId", 7),
        put_in(good, ["rateLimits", "planType"], %{}),
        put_in(good, ["rateLimits", "primary"], nil) |> put_in(["rateLimits", "secondary"], nil),
        put_in(good, ["rateLimits", "primary", "usedPercent"], "42"),
        put_in(good, ["rateLimits", "primary", "windowDurationMins"], nil),
        put_in(good, ["rateLimits", "primary", "resetsAt"], "later"),
        # Two windows of one length cannot both be shown.
        put_in(good, ["rateLimits", "secondary", "windowDurationMins"], 300)
      ]

      for answer <- bad do
        assert Codex.rate_limits(answer, @now) == {:error, :unexpected_shape}, inspect(answer)
      end
    end
  end

  describe "AppServer" do
    @describetag :tmp_dir

    # A stand-in for `codex app-server`: it starts a grandchild that
    # outlives it unless its group is stopped, notes both process IDs and
    # each request it is sent, and answers account/rateLimits/read with the
    # fixture, or as `mode` says.
    @fake """
    #!/bin/sh
    [ "$1" = app-server ] || exit 64
    sleep 300 </dev/null >/dev/null 2>&1 &
    echo "$$ $!" >> "$FAKE_DIR/pids"
    pwd > "$FAKE_DIR/cwd"
    case "$(cat "$FAKE_DIR/mode" 2>/dev/null)" in
      early) echo '{"method":"account/updated","params":{}}'; exit 3 ;;
    esac
    while IFS= read -r line; do
      case "$line" in
        *account/rateLimits/read*)
          id=$(printf '%s' "$line" | sed 's/^{"id":\\([0-9]*\\),.*/\\1/')
          echo "$id" >> "$FAKE_DIR/requests"
          case "$(cat "$FAKE_DIR/mode" 2>/dev/null)" in
            exit) exit 3 ;;
            hang) ;;
            flood) head -c 5000 /dev/zero | tr '\\0' a ;;
            tricky)
              echo "joseph-pid 4242"
              printf '{"id":%s,"method":"item/tool/requestUserInput","params":{}}\\n' "$id"
              printf '{"method":"account/updated","params":{}}\\n'
              printf '{"id":%s,"result":%s}\\n' "$id" "$(cat "$FAKE_DIR/answer.json")" ;;
            *) printf '{"id":%s,"result":%s}\\n' "$id" "$(cat "$FAKE_DIR/answer.json")" ;;
          esac ;;
      esac
    done
    """

    setup %{tmp_dir: dir} do
      codex = Path.join(dir, "codex")
      File.write!(codex, @fake)
      File.chmod!(codex, 0o755)
      answer = @fixture |> File.read!() |> Jason.decode!() |> Jason.encode!()
      File.write!(Path.join(dir, "answer.json"), answer)
      name = :"app_server_#{System.unique_integer([:positive])}"

      opts = [
        name: name,
        command: codex,
        env: [{"FAKE_DIR", dir}],
        # Enough for a busy machine to start two shells and answer.
        timeout: 10_000,
        max_line: 2_000
      ]

      %{dir: dir, name: name, opts: opts}
    end

    defp start(opts) do
      start_supervised!(%{id: :app_server, start: {AppServer, :start_link, [opts]}})
    end

    # Each app server's process ID and its grandchild's.
    defp pids(dir) do
      case File.read(Path.join(dir, "pids")) do
        {:ok, text} ->
          for line <- String.split(text, "\n", trim: true),
              do: line |> String.split() |> Enum.map(&String.to_integer/1)

        _ ->
          []
      end
    end

    # The requests the app servers were sent, by ID.
    defp requests(dir) do
      case File.read(Path.join(dir, "requests")) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _ -> []
      end
    end

    defp running?(os_pid) do
      case File.read("/proc/#{os_pid}/stat") do
        {:ok, stat} -> not (stat |> String.split(") ") |> List.last() |> String.starts_with?("Z"))
        _ -> false
      end
    end

    defp eventually(fun, tries \\ 100) do
      cond do
        fun.() -> true
        tries == 0 -> flunk("condition never held")
        true -> Process.sleep(30) && eventually(fun, tries - 1)
      end
    end

    defp restarted(name, old) do
      eventually(fn -> Process.whereis(name) not in [nil, old] end)
      Process.whereis(name)
    end

    test "keeps one app server for every read", %{dir: dir, name: name, opts: opts} do
      start(opts)
      assert {:ok, %{"accountId" => "codex-acct-1"}} = AppServer.read(name)
      assert {:ok, _} = AppServer.read(name)
      assert [[codex, child]] = pids(dir)
      assert AppServer.os_pid(name) == codex
      assert running?(codex) and running?(child)

      stop_supervised!(:app_server)
      eventually(fn -> not running?(codex) and not running?(child) end)
    end

    test "starts Codex only when asked, and stops it when no request comes",
         %{dir: dir, name: name, opts: opts} do
      server = start(Keyword.put(opts, :idle, 300))
      Process.sleep(100)
      assert pids(dir) == []
      assert AppServer.os_pid(name) == nil

      assert {:ok, _} = AppServer.read(name)
      [[codex, child]] = pids(dir)
      assert running?(codex) and running?(child)

      eventually(fn -> not running?(codex) and not running?(child) end)
      assert AppServer.os_pid(name) == nil
      # Codex stopped; the process that owns it did not.
      assert Process.whereis(name) == server

      assert {:ok, _} = AppServer.read(name)
      assert [_, [codex2, _child2]] = pids(dir)
      assert codex2 != codex and running?(codex2)
    end

    test "is started again when the app server dies, with nothing left over",
         %{dir: dir, name: name, opts: opts} do
      first = start(opts)
      assert {:ok, _} = AppServer.read(name)
      [[codex, child]] = pids(dir)

      System.cmd("kill", ["-KILL", "#{codex}"])
      second = restarted(name, first)

      eventually(fn -> not running?(codex) and not running?(child) end)
      assert AppServer.os_pid(name) == nil

      assert {:ok, _} = AppServer.read(name)
      assert [_, [codex2, _child2]] = pids(dir)
      assert codex2 != codex
      assert Process.whereis(name) == second
    end

    test "answers an error and starts again when the app server exits",
         %{dir: dir, name: name, opts: opts} do
      first = start(opts)
      File.write!(Path.join(dir, "mode"), "exit")
      assert AppServer.read(name) == {:error, {:exited, 3}}
      restarted(name, first)

      assert requests(dir) == ["1"]
      assert [[codex, child]] = pids(dir)
      eventually(fn -> not running?(codex) and not running?(child) end)
    end

    test "stops what Codex started when Codex speaks and leaves at once",
         %{dir: dir, name: name, opts: opts} do
      first = start(opts)
      File.write!(Path.join(dir, "mode"), "early")

      # The owner is held back until Codex has gone, so that it reads the
      # first lines only then: the request reaches it before the hold does.
      request = :gen_server.send_request(first, :read)
      :ok = :sys.suspend(first)

      eventually(fn ->
        match?([[_codex, _child]], pids(dir)) and not running?(hd(hd(pids(dir))))
      end)

      [[codex, child]] = pids(dir)
      assert running?(child)
      :ok = :sys.resume(first)

      assert :gen_server.wait_response(request, 5_000) == {:reply, {:error, {:exited, 3}}}
      restarted(name, first)

      assert requests(dir) == []
      eventually(fn -> not running?(codex) and not running?(child) end)
    end

    test "does not start Codex when the shell gives it no process group",
         %{dir: dir, name: name, opts: opts} do
      # bash, with job control taken out of the script it is given.
      shell = Path.join(dir, "shell")

      File.write!(shell, """
      #!/usr/bin/env bash
      script=${2//set -m/}
      shift 2
      exec bash -c "$script" "$@"
      """)

      File.chmod!(shell, 0o755)
      start(Keyword.put(opts, :shell, shell))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert AppServer.read(name) == {:error, :no_process_group}
        end)

      assert log =~ "Codex's usage is not polled: bash gave Codex no process group"
      assert pids(dir) == []
    end

    test "answers an error and starts again when the app server hangs",
         %{dir: dir, name: name, opts: opts} do
      first = start(Keyword.put(opts, :timeout, 1_000))
      File.write!(Path.join(dir, "mode"), "hang")
      assert AppServer.read(name) == {:error, :timeout}
      restarted(name, first)

      # The stand-in was started, once, and got the request it left
      # unanswered.
      assert requests(dir) == ["1"]
      assert [[codex, child]] = pids(dir)
      eventually(fn -> not running?(codex) and not running?(child) end)
    end

    test "takes only answers to its own requests, and the first process ID alone",
         %{dir: dir, name: name, opts: opts} do
      start(opts)
      File.write!(Path.join(dir, "mode"), "tricky")
      assert {:ok, %{"accountId" => "codex-acct-1"}} = AppServer.read(name)
      [[codex, _child]] = pids(dir)
      assert AppServer.os_pid(name) == codex
    end

    test "starts in a folder of its own, closed to others", %{dir: dir, name: name, opts: opts} do
      start(opts)
      assert {:ok, _} = AppServer.read(name)
      cwd = dir |> Path.join("cwd") |> File.read!() |> String.trim()
      assert cwd == Path.join(Joseph.Paths.get(:runtime), "usage-codex")
      assert {:ok, %File.Stat{mode: mode}} = File.stat(cwd)
      assert Bitwise.band(mode, 0o777) == 0o700
    end

    test "is not run in a folder that fails the check, and says why",
         %{dir: dir, name: name, opts: opts} do
      elsewhere = Path.join(dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      folder = Path.join(dir, "usage-codex")
      File.ln_s!(elsewhere, folder)

      start(Keyword.put(opts, :folder, folder))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:unsafe_folder, reason}} = AppServer.read(name)
          assert reason =~ "symbolic link"
        end)

      assert log =~ "Codex's usage is not polled: #{folder} is a symbolic link"
      assert pids(dir) == []
      assert AppServer.os_pid(name) == nil
    end

    test "gives up on a line too long to be an answer", %{dir: dir, name: name, opts: opts} do
      first = start(opts)
      File.write!(Path.join(dir, "mode"), "flood")
      assert AppServer.read(name) == {:error, :line_too_long}
      restarted(name, first)
    end

    test "says when there is no Codex", %{name: name, opts: opts} do
      start(Keyword.put(opts, :command, "/nonexistent/codex"))
      assert AppServer.read(name) == {:error, :codex_not_found}
    end
  end
end
