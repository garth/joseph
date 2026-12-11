defmodule Joseph.Usage.CodexTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.Codex
  alias Joseph.Usage.Codex.AppServer

  @fixtures Path.expand("../../support/fixtures/usage", __DIR__)
  @seen ~U[2026-12-11 07:00:36Z]

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!()

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "joseph-usage-cx-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # A stand-in for `codex app-server`: it answers the request numbered 2
  # with `answer`, after the noise the real one writes first.
  defp fake_codex(dir, answer) do
    path = Path.join(dir, "codex")
    File.write!(Path.join(dir, "answer.json"), answer)

    File.write!(path, """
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

    File.chmod!(path, 0o755)
    path
  end

  describe "the answer of the app server" do
    test "gives the five-hour and the weekly window of ChatGPT Plus" do
      response = Jason.decode!(fixture("rate_limits.json"))

      assert [five_hour, weekly] = Codex.rate_limits(response, @seen)

      assert five_hour == %{
               key: "five_hour",
               label: "5-hour",
               model: nil,
               window_minutes: 300,
               used_percent: 12.0,
               resets_at: DateTime.from_unix!(1_796_987_935),
               observed_at: @seen,
               source: "app_server",
               plan: "plus"
             }

      assert %{key: "seven_day", label: "Weekly", used_percent: 4.0, window_minutes: 10_080} =
               weekly
    end

    test "a limit of its own for a model is kept apart from the plan's" do
      response = %{
        "rateLimits" => %{"limitId" => "codex", "primary" => %{"usedPercent" => 1}},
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

      assert [astra, plan] = Codex.rate_limits(response, @seen)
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

      assert [%{key: "thirty_day", label: "30-day", plan: "free", used_percent: 2.0}] =
               Codex.rate_limits(response, @seen)
    end

    test "names a window of any other length by its length" do
      snapshot = %{
        "primary" => %{"usedPercent" => 1, "windowDurationMins" => 180},
        "secondary" => %{"usedPercent" => 2}
      }

      assert [%{key: "180m", label: "3-hour"}, %{key: "secondary", label: "Secondary"}] =
               Codex.snapshot(snapshot, @seen, "app_server")

      assert Codex.snapshot("nonsense", @seen, "app_server") == []
    end
  end

  describe "a rollout file" do
    test "gives the limits of its last request, with when Codex wrote them" do
      assert %{readings: [five_hour, weekly], observed_at: observed_at, replaces: []} =
               Codex.rollout(fixture("rollout.jsonl"))

      assert observed_at == ~U[2026-12-11 07:00:26.979Z]
      assert %{key: "five_hour", used_percent: 3.0, source: "rollout", plan: "plus"} = five_hour
      assert %{key: "seven_day", used_percent: 1.0} = weekly
      assert weekly.resets_at == DateTime.from_unix!(1_797_574_735)
    end

    test "gives nothing when no request has been answered, or the lines are not JSON" do
      assert Codex.rollout("") == nil
      assert Codex.rollout(~s({"type":"session_meta","payload":{}}\n)) == nil
      assert Codex.rollout(~s({"rate_limits": tru\n)) == nil

      assert Codex.rollout(~s({"timestamp":"x","payload":{"rate_limits":{"primary":{}}}}\n)) ==
               nil
    end

    test "the newest file that has the limits is the one read" do
      sessions = tmp_dir()
      day = Path.join(sessions, "2026/12/11")
      File.mkdir_p!(day)

      old = Path.join(day, "rollout-2026-12-11T06-00-00-old.jsonl")

      File.write!(
        old,
        String.replace(fixture("rollout.jsonl"), ~s("used_percent":3.0), ~s("used_percent":9.0))
      )

      File.touch!(old, System.os_time(:second) - 600)

      new = Path.join(day, "rollout-2026-12-11T07-00-00-new.jsonl")
      File.write!(new, fixture("rollout.jsonl"))
      File.touch!(new, System.os_time(:second) - 60)

      # A session that has asked the model nothing yet.
      File.write!(Path.join(day, "rollout-2026-12-11T07-10-00-empty.jsonl"), "{}\n")

      assert %{readings: [%{used_percent: 3.0} | _]} = Codex.read_rollouts(sessions)
      assert Codex.read_rollouts(Path.join(sessions, "nowhere")) == nil
    end
  end

  describe "asking the app server" do
    test "sends the request and returns the answer" do
      dir = tmp_dir()
      answer = Jason.encode!(%{id: 2, result: Jason.decode!(fixture("rate_limits.json"))})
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
             } =
               Jason.decode!(first)

      assert %{"method" => "initialized"} = Jason.decode!(second)

      assert %{
               "id" => 2,
               "method" => "account/rateLimits/read",
               "params" => %{"excludeResetCreditDetails" => true}
             } = Jason.decode!(third)
    end

    test "an error from Codex, such as not being signed in, is an error" do
      dir = tmp_dir()
      codex = fake_codex(dir, ~s({"id":2,"error":{"code":-32600,"message":"not signed in"}}))
      assert AppServer.read(command: codex) == {:error, "not signed in"}
    end

    test "a Codex that leaves without answering is an error" do
      dir = tmp_dir()
      path = Path.join(dir, "codex")
      File.write!(path, "#!/bin/sh\nexit 3\n")
      File.chmod!(path, 0o755)

      assert AppServer.read(command: path) == {:error, {:exited, 3}}
    end

    test "a Codex that never answers is given up on" do
      dir = tmp_dir()
      path = Path.join(dir, "codex")
      File.write!(path, "#!/bin/sh\nwhile IFS= read -r line; do :; done\n")
      File.chmod!(path, 0o755)

      assert AppServer.read(command: path, timeout: 200) == {:error, :timeout}
    end

    test "a Codex that never answers and ignores the end of its input is stopped" do
      dir = tmp_dir()
      path = Path.join(dir, "codex")
      pid_file = Path.join(dir, "pid")

      # It takes no notice of its input closing, nor of being asked to stop.
      File.write!(path, """
      #!/bin/sh
      echo $$ > "#{pid_file}"
      trap '' TERM
      exec sleep 600 < /dev/null
      """)

      File.chmod!(path, 0o755)

      assert AppServer.read(command: path, timeout: 300) == {:error, :timeout}

      pid = pid_file |> File.read!() |> String.trim()
      assert {_output, status} = System.cmd("sh", ["-c", ~s(kill -0 "$1" 2>/dev/null), "sh", pid])
      assert status != 0, "the stand-in for Codex is still running"
    end

    test "no Codex is an error" do
      assert AppServer.read(command: "/nowhere/codex") == {:error, :codex_not_found}
    end

    test "an answer of a shape not known replaces nothing" do
      dir = tmp_dir()
      codex = fake_codex(dir, ~s({"id":2,"result":{"limits":[{"kind":"weekly","used":40}]}}))
      sessions = Path.join(dir, "sessions/2026/12/11")
      File.mkdir_p!(sessions)
      File.write!(Path.join(sessions, "rollout-x.jsonl"), fixture("rollout.jsonl"))

      assert [%{readings: [_, _], replaces: []}] =
               Codex.collect(command: codex, sessions: Path.join(dir, "sessions"))
    end

    test "a broken session file leaves the app server's answer, and its contents are not logged" do
      dir = tmp_dir()
      answer = Jason.encode!(%{id: 2, result: Jason.decode!(fixture("rate_limits.json"))})
      codex = fake_codex(dir, answer)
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
        ExUnit.CaptureLog.capture_log(fn ->
          assert [%{replaces: ["app_server", "rollout"], readings: [_, _]}] =
                   Codex.collect(command: codex, sessions: Path.join(dir, "sessions"))
        end)

      refute log =~ "do-not-log-me"
    end

    test "a limit whose names are not text is still read" do
      snapshot = %{
        "limitId" => 7,
        "limitName" => %{"x" => 1},
        "planType" => 3,
        "primary" => %{"usedPercent" => 5, "windowDurationMins" => 300}
      }

      assert [%{key: "five_hour", label: "5-hour", plan: nil}] =
               Codex.snapshot(snapshot, @seen, "app_server")

      assert Codex.rate_limits("nonsense", @seen) == []
    end

    test "collect records what the app server and the rollouts give" do
      dir = tmp_dir()
      answer = Jason.encode!(%{id: 2, result: Jason.decode!(fixture("rate_limits.json"))})
      codex = fake_codex(dir, answer)

      assert [%{readings: [_, _], replaces: ["app_server", "rollout"]}] =
               Codex.collect(command: codex, sessions: Path.join(dir, "sessions"))

      assert Codex.collect(app_server: false, sessions: Path.join(dir, "sessions")) == []
    end
  end
end
