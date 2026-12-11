defmodule Joseph.Usage.CodexTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Joseph.Usage.Codex
  alias Joseph.Usage.Codex.AppServer

  @fixtures Path.expand("../../support/fixtures/usage", __DIR__)
  @seen ~U[2026-12-11 07:00:36Z]

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!()
  defp response, do: Jason.decode!(fixture("rate_limits.json"))

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "joseph-usage-cx-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp script(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, text)
    File.chmod!(path, 0o755)
    path
  end

  # A stand-in for `codex app-server`: it answers the request numbered 2
  # with `answer`, after the noise the real one writes first.
  defp fake_codex(dir, answer) do
    File.write!(Path.join(dir, "answer.json"), answer)

    script(dir, "codex", """
    #!/bin/sh
    [ "$1" = "app-server" ] || exit 64
    echo "$CODEX_HOME" > "#{dir}/home"
    while IFS= read -r line; do
      echo "$line" >> "#{dir}/requests"
      case "$line" in
        *'"id":1'*) echo '{"id":1,"result":{"userAgent":"x"}}' ;;
        *'"id":2'*)
          echo '{"method":"skills/changed","params":{}}'
          cat "#{dir}/answer.json"
          echo
          ;;
      esac
    done
    """)
  end

  defp alive?(pid) do
    {_output, status} = System.cmd("sh", ["-c", ~s(kill -0 "$1" 2>/dev/null), "sh", pid])
    status == 0
  end

  describe "the answer of the app server" do
    test "gives the five-hour and the weekly window of ChatGPT Plus, with the account" do
      assert {:ok, answer} = Codex.rate_limits(response(), @seen)

      assert %{
               observed_at: @seen,
               account: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
               plan: "plus",
               allowed: true,
               readings: [five_hour, weekly]
             } = answer

      assert five_hour == %{
               key: "five_hour",
               label: "5-hour",
               model: nil,
               window_minutes: 300,
               used_percent: 12.0,
               resets_at: DateTime.from_unix!(1_796_987_935)
             }

      assert %{key: "seven_day", label: "Weekly", used_percent: 4.0, window_minutes: 10_080} =
               weekly
    end

    # Review 2: ordinaryUsageAllowed false was dropped.
    test "keeps that the account may not use its allowance" do
      assert {:ok, %{allowed: false}} =
               Codex.rate_limits(Map.put(response(), "ordinaryUsageAllowed", false), @seen)

      assert {:ok, %{allowed: nil}} =
               Codex.rate_limits(Map.delete(response(), "ordinaryUsageAllowed"), @seen)
    end

    test "a limit of its own for a model is kept apart from the plan's" do
      response = %{
        "rateLimits" => %{
          "limitId" => "codex",
          "primary" => %{"usedPercent" => 1, "resetsAt" => 100}
        },
        "rateLimitsByLimitId" => %{
          "codex" => %{
            "limitId" => "codex",
            "primary" => %{"usedPercent" => 10, "windowDurationMins" => 300, "resetsAt" => 100}
          },
          "codex_astra" => %{
            "limitId" => "codex_astra",
            "limitName" => "Astra",
            "normalModelSlug" => "gpt-6.2-astra",
            "primary" => %{"usedPercent" => 55, "windowDurationMins" => 10_080}
          }
        }
      }

      assert {:ok, %{readings: [astra, plan]}} = Codex.rate_limits(response, @seen)
      assert %{key: "five_hour", label: "5-hour", used_percent: 10.0, model: nil} = plan

      assert %{
               key: "codex_astra:seven_day",
               label: "Astra · Weekly",
               model: "gpt-6.2-astra",
               used_percent: 55.0,
               resets_at: nil
             } = astra
    end

    test "falls back to the single limit when there is no list by ID" do
      response = %{
        "rateLimits" => %{
          "limitId" => "codex",
          "planType" => "free",
          "primary" => %{"usedPercent" => 2, "windowDurationMins" => 43_200, "resetsAt" => 100},
          "secondary" => nil
        },
        "rateLimitsByLimitId" => nil
      }

      assert {:ok, %{plan: "free", readings: [%{key: "thirty_day", label: "30-day"}]}} =
               Codex.rate_limits(response, @seen)
    end

    test "names a window of any other length by its length" do
      snapshot = %{
        "primary" => %{"usedPercent" => 1, "windowDurationMins" => 180},
        "secondary" => %{"usedPercent" => 2, "resetsAt" => 100}
      }

      assert {:ok, %{readings: [%{key: "180m", label: "3-hour"}, %{key: "secondary"}]}} =
               Codex.limit(snapshot, nil)
    end

    # Review 2: a weekly figure the parser did not recognise left the
    # five-hour one alone, and that deleted the stored weekly window.
    test "an answer with any part of the wrong shape is refused whole" do
      bad = fn path, value -> response() |> put_in(path, value) |> Codex.rate_limits(@seen) end
      weekly = ["rateLimitsByLimitId", "codex", "secondary"]

      for {path, value} <- [
            {weekly ++ ["usedPercent"], "4%"},
            {weekly ++ ["usedPercent"], -1},
            {weekly ++ ["windowDurationMins"], 0},
            {weekly ++ ["resetsAt"], "tomorrow"},
            {weekly, %{"usedPercent" => 4}},
            {weekly, "4"},
            {["rateLimits", "primary", "usedPercent"], nil},
            {["rateLimits"], nil},
            {["rateLimitsByLimitId"], []},
            {["rateLimitsByLimitId", "codex", "planType"], 3},
            {["rateLimitsByLimitId", "codex", "limitName"], %{"x" => 1}},
            {["accountId"], 7},
            {["ordinaryUsageAllowed"], "yes"}
          ] do
        assert bad.(path, value) == {:error, :unexpected_shape}, inspect({path, value})
      end

      assert Codex.rate_limits("nonsense", @seen) == {:error, :unexpected_shape}
    end

    test "an answer with no window at all, or two of one name, is refused" do
      empty = %{"rateLimits" => %{"limitId" => "codex", "primary" => nil, "secondary" => nil}}
      assert Codex.rate_limits(empty, @seen) == {:error, :unexpected_shape}

      twice = %{
        "rateLimits" => %{
          "primary" => %{"usedPercent" => 1, "windowDurationMins" => 300},
          "secondary" => %{"usedPercent" => 2, "windowDurationMins" => 300}
        }
      }

      assert Codex.rate_limits(twice, @seen) == {:error, :unexpected_shape}
    end
  end

  describe "a rollout file" do
    test "gives the limits of its last request, with when Codex wrote them" do
      assert {:ok, %{readings: [five_hour, weekly], observed_at: observed_at, plan: "plus"}} =
               Codex.rollout(fixture("rollout.jsonl"))

      assert observed_at == ~U[2026-12-11 07:00:26.979Z]
      assert %{key: "five_hour", used_percent: 3.0} = five_hour
      assert %{key: "seven_day", used_percent: 1.0} = weekly
      assert weekly.resets_at == DateTime.from_unix!(1_797_574_735)
    end

    test "gives nothing when no request has been answered, and passes over lines that are not JSON" do
      assert Codex.rollout("") == :none
      assert Codex.rollout(~s({"type":"session_meta","payload":{}}\n)) == :none
      assert Codex.rollout(~s({"payload":{"type":"token_count","rate_limits":null}}\n)) == :none

      # The last line half written.
      assert {:ok, %{readings: [%{used_percent: 3.0}, _]}} =
               Codex.rollout(fixture("rollout.jsonl") <> ~s({"rate_limits": tru))
    end

    test "a request's limits of the wrong shape are an error" do
      line = fn limits, stamp ->
        Jason.encode!(%{
          "timestamp" => stamp,
          "payload" => %{"type" => "token_count", "rate_limits" => limits}
        })
      end

      good = %{"primary" => %{"used_percent" => 1.0, "window_minutes" => 300}}

      assert Codex.rollout(
               line.(%{"primary" => %{"used_percent" => "1"}}, "2026-12-11T07:00:00Z")
             ) ==
               {:error, :unexpected_shape}

      assert Codex.rollout(line.(good, %{"marker" => "x"})) == {:error, :unexpected_shape}
      assert {:ok, _answer} = Codex.rollout(line.(good, "2026-12-11T07:00:00Z"))
    end

    defp rollout_file(day, name, text, age) do
      path = Path.join(day, "rollout-#{name}.jsonl")
      File.write!(path, text)
      File.touch!(path, System.os_time(:second) - age)
      path
    end

    test "the newest file that has the limits is the one read" do
      sessions = tmp_dir()
      day = Path.join(sessions, "2026/12/11")
      File.mkdir_p!(day)

      nine =
        String.replace(fixture("rollout.jsonl"), ~s("used_percent":3.0), ~s("used_percent":9.0))

      rollout_file(day, "old", nine, 600)
      rollout_file(day, "new", fixture("rollout.jsonl"), 60)
      # A session that has asked the model nothing yet.
      rollout_file(day, "empty", "{}\n", 5)

      assert {:ok, %{readings: [%{used_percent: 3.0} | _]}} = Codex.read_rollouts(sessions)
      assert Codex.read_rollouts(Path.join(sessions, "nowhere")) == :none
    end

    # Review 2: empty files were passed over only among the five newest.
    test "however many newer files have no limits, an older one with them is read" do
      sessions = tmp_dir()
      day = Path.join(sessions, "2026/12/11")
      File.mkdir_p!(day)

      rollout_file(day, "old", fixture("rollout.jsonl"), 600)
      for n <- 1..8, do: rollout_file(day, "empty-#{n}", "{}\n", n)

      assert {:ok, %{readings: [_, _]}} = Codex.read_rollouts(sessions)

      # Files older than the answer already stored cannot be newer.
      assert Codex.read_rollouts(sessions, DateTime.utc_now()) == :none
    end
  end

  describe "asking the app server" do
    test "sends the request and returns the answer" do
      dir = tmp_dir()
      answer = Jason.encode!(%{id: 2, result: response()})
      codex = fake_codex(dir, answer)

      assert {:ok, %{"rateLimits" => %{"planType" => "plus"}}} =
               AppServer.read(command: codex, home: Path.join(dir, "codex-home"))

      assert File.read!(Path.join(dir, "home")) == Path.join(dir, "codex-home") <> "\n"

      assert [first, second, third] =
               dir |> Path.join("requests") |> File.read!() |> String.split("\n", trim: true)

      assert %{
               "id" => 1,
               "method" => "initialize",
               "params" => %{"clientInfo" => %{"name" => "joseph"}}
             } = Jason.decode!(first)

      assert %{"method" => "initialized"} = Jason.decode!(second)

      assert %{
               "id" => 2,
               "method" => "account/rateLimits/read",
               "params" => %{"excludeResetCreditDetails" => true}
             } = Jason.decode!(third)
    end

    test "an error from Codex, such as not being signed in, is an error with its code alone" do
      dir = tmp_dir()
      codex = fake_codex(dir, ~s({"id":2,"error":{"code":-32600,"message":"not signed in"}}))
      assert AppServer.read(command: codex) == {:error, {:rpc_error, -32_600}}
    end

    test "a Codex that leaves without answering is an error" do
      path = script(tmp_dir(), "codex", "#!/bin/sh\nexit 3\n")
      assert AppServer.read(command: path) == {:error, {:exited, 3}}
    end

    test "a Codex that never answers is given up on" do
      path = script(tmp_dir(), "codex", "#!/bin/sh\nwhile IFS= read -r line; do :; done\n")
      assert AppServer.read(command: path, timeout: 300) == {:error, :timeout}
    end

    test "a Codex that never answers and ignores the end of its input is stopped" do
      dir = tmp_dir()
      pid_file = Path.join(dir, "pid")

      # It takes no notice of its input closing, nor of being asked to stop.
      path =
        script(dir, "codex", """
        #!/bin/sh
        echo $$ > "#{pid_file}"
        trap '' TERM
        exec sleep 600 < /dev/null
        """)

      assert AppServer.read(command: path, timeout: 300) == {:error, :timeout}
      refute alive?(pid_file |> File.read!() |> String.trim()), "the stand-in is still running"
    end

    # Review 2: the stand-in kept the wrapper's PID, so a launcher that
    # waits for a child of its own was not covered, and the child lived on.
    test "a wrapper that starts Codex as a child is stopped with its child" do
      dir = tmp_dir()

      path =
        script(dir, "codex", """
        #!/bin/sh
        trap '' TERM
        sh -c 'trap "" TERM; echo $$ > "#{dir}/child"; exec sleep 600' < /dev/null &
        echo $$ > "#{dir}/wrapper"
        wait
        """)

      assert AppServer.read(command: path, timeout: 300) == {:error, :timeout}

      for name <- ["wrapper", "child"] do
        pid = dir |> Path.join(name) |> File.read!() |> String.trim()
        refute alive?(pid), "the #{name} is still running"
      end
    end

    test "no Codex, or a Codex home that cannot be a path, is an error" do
      assert AppServer.read(command: "/nowhere/codex") == {:error, :codex_not_found}

      codex = fake_codex(tmp_dir(), "{}")
      assert AppServer.read(command: codex, home: <<0xFF, 0xFE>>) == {:error, :bad_home}
      assert AppServer.read(command: codex, home: "a\0b") == {:error, :bad_home}
    end

    # Review 2: an exception in the linked task crashed the caller and was
    # logged with its message.
    test "anything that goes wrong in the process that holds the port stays there" do
      codex = fake_codex(tmp_dir(), "{}")
      sh = System.find_executable("sh")

      log =
        capture_log(fn ->
          assert {:error, {:crashed, ArgumentError}} =
                   AppServer.run(sh, codex, [{:not_a_name, "secret-value"}], 1_000)
        end)

      refute log =~ "secret-value"
      assert Process.alive?(self())
    end

    test "an answer of a shape not known is an error, and the rollouts are still read" do
      dir = tmp_dir()
      codex = fake_codex(dir, ~s({"id":2,"result":{"limits":[{"kind":"weekly","used":40}]}}))
      sessions = Path.join(dir, "sessions/2026/12/11")
      File.mkdir_p!(sessions)
      File.write!(Path.join(sessions, "rollout-x.jsonl"), fixture("rollout.jsonl"))

      assert [
               {"app_server", {:error, :unexpected_shape}},
               {"rollout", {:ok, %{readings: [_, _]}}}
             ] = Codex.collect(command: codex, sessions: Path.join(dir, "sessions"))
    end

    test "a broken session file leaves the app server's answer, and its contents are not logged" do
      dir = tmp_dir()
      codex = fake_codex(dir, Jason.encode!(%{id: 2, result: response()}))
      sessions = Path.join(dir, "sessions/2026/12/11")
      File.mkdir_p!(sessions)

      broken =
        fixture("rollout.jsonl")
        |> String.split("\n", trim: true)
        |> Enum.map_join("\n", fn line ->
          case Jason.decode!(line) do
            %{"timestamp" => _} = event ->
              Jason.encode!(%{event | "timestamp" => %{"marker" => "do-not-log-me"}})

            _ ->
              line
          end
        end)

      File.write!(Path.join(sessions, "rollout-x.jsonl"), broken)

      log =
        capture_log(fn ->
          assert [
                   {"app_server", {:ok, %{readings: [_, _]}}},
                   {"rollout", {:error, :unexpected_shape}}
                 ] = Codex.collect(command: codex, sessions: Path.join(dir, "sessions"))
        end)

      refute log =~ "do-not-log-me"
    end

    test "without the app server, only the rollouts are read" do
      assert [{"rollout", :none}] =
               Codex.collect(app_server: false, sessions: Path.join(tmp_dir(), "sessions"))
    end
  end
end
