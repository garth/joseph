defmodule Joseph.UsageTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Repo
  alias Joseph.Usage
  alias Joseph.Usage.{Collector, Sample}

  @now ~U[2026-12-11 12:00:00Z]

  defp window(name, percent, resets_at \\ ~U[2026-12-11 14:00:00Z]) do
    %{window: name, label: name, model: nil, minutes: 300, percent: percent, resets_at: resets_at}
  end

  defp reading(harness, source, observed_at, windows, extra \\ %{}) do
    Map.merge(
      %{harness: harness, source: source, observed_at: observed_at, windows: windows},
      extra
    )
  end

  defp shown(now \\ @now) do
    for h <- Usage.current(now), w <- h.windows, into: %{}, do: {{h.harness, w.window}, w}
  end

  test "keeps the newest reading of each window and every reading as a sample" do
    Usage.subscribe()

    Usage.record(
      reading("codex", "app_server", ~U[2026-12-11 11:00:00Z], [window("five_hour", 10)])
    )

    assert_receive :usage_changed

    Usage.record(
      reading("codex", "app_server", ~U[2026-12-11 11:05:00Z], [window("five_hour", 12)])
    )

    # An older reading, as of a file read again, changes nothing.
    Usage.record(
      reading("codex", "app_server", ~U[2026-12-11 10:00:00Z], [window("five_hour", 99)])
    )

    Usage.record(
      reading("codex", "app_server", ~U[2026-12-11 11:05:00Z], [window("five_hour", 12)])
    )

    assert %{{"codex", "five_hour"} => %{percent: 12.0, state: :current}} = shown()
    assert Repo.all(from s in Sample, select: s.percent, order_by: s.observed_at) == [10.0, 12.0]
  end

  test "a window whose reset has passed shows no figure" do
    Usage.record(
      reading("codex", "app_server", @now, [window("five_hour", 80, ~U[2026-12-11 12:30:00Z])])
    )

    assert %{{"codex", "five_hour"} => %{percent: 80.0}} = shown()

    assert %{{"codex", "five_hour"} => %{percent: nil, state: :reset}} =
             shown(~U[2026-12-11 13:00:00Z])
  end

  test "another account or plan clears the harness and starts afresh" do
    account = %{account: "a", plan: "Ultra"}

    Usage.record(
      reading(
        "claude-code",
        "usage_cache",
        ~U[2026-12-11 10:00:00Z],
        [window("model:fable:10080", 90)],
        account
      )
    )

    Usage.record(
      reading("claude-code", "status_line", ~U[2026-12-11 10:30:00Z], [window("seven_day", 50)])
    )

    Usage.record_error("claude-code", "status_line", :status_command_failed)
    Usage.record(reading("codex", "app_server", @now, [window("five_hour", 5)], %{account: "c"}))

    assert map_size(shown()) == 3

    # The plan alone changing counts too.
    Usage.record(
      reading(
        "claude-code",
        "usage_cache",
        ~U[2026-12-11 09:00:00Z],
        [window("model:fable:10080", 3)],
        %{
          account: "a",
          plan: "Max"
        }
      )
    )

    assert [claude, codex] = Usage.current(@now)
    assert claude.plan == "Max"
    assert claude.annotations == []
    assert [%{window: "model:fable:10080", percent: 3.0}] = claude.windows
    assert [%{window: "five_hour"}] = codex.windows

    # A status line saved before the change is about the old account.
    Usage.record(
      reading("claude-code", "status_line", ~U[2026-12-11 10:30:00Z], [window("seven_day", 50)])
    )

    refute Map.has_key?(shown(), {"claude-code", "seven_day"})

    Usage.record(
      reading("claude-code", "status_line", DateTime.add(DateTime.utc_now(), 5), [
        window("seven_day", 1)
      ])
    )

    assert %{{"claude-code", "seven_day"} => %{percent: 1.0}} = shown()

    # The samples stay: they are history.
    assert Repo.aggregate(Sample, :count) == 5
  end

  test "errors and Codex's warning are annotations on the harness" do
    Usage.record_error("claude-code", "status_line", :status_command_failed)
    assert [%{annotations: [%{kind: :error, message: message}]}] = Usage.current(@now)
    assert message =~ "status line could not be read (status_command_failed)"

    Usage.record(reading("claude-code", "status_line", @now, [window("five_hour", 1)]))

    Usage.record(
      reading("codex", "app_server", @now, [window("five_hour", 1)], %{allowed: false})
    )

    assert [%{annotations: []}, %{annotations: [%{kind: :not_allowed}]}] = Usage.current(@now)
  end

  test "prunes samples older than thirty days" do
    old = DateTime.add(@now, -31 * 86_400)
    Usage.record(reading("codex", "app_server", old, [window("five_hour", 1)]))
    Usage.record(reading("codex", "app_server", @now, [window("five_hour", 2)]))

    assert Usage.prune(@now) == 1
    assert Repo.all(from s in Sample, select: s.percent) == [2.0]
  end

  @tag :tmp_dir
  test "the collector records the status line, and an error without losing figures",
       %{tmp_dir: dir} do
    session = Path.join(dir, "s1")
    File.mkdir_p!(session)

    File.write!(
      Path.join(session, "status-line.json"),
      ~s({"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":1797030000}}})
    )

    Collector.collect_status_lines(dir)

    assert %{
             {"claude-code", "five_hour"} => %{percent: 20.0, source: "status_line", stale: false}
           } =
             shown()

    File.write!(Path.join(session, "status-line.error"), "jq\n")
    File.touch!(Path.join(session, "status-line.error"), System.os_time(:second) + 5)
    Collector.collect_status_lines(dir)

    assert [%{annotations: [%{kind: :error, message: message}], windows: [window]}] =
             Usage.current(@now)

    assert message =~ "status line could not be read (status_command_failed)"
    assert %{percent: 20.0, stale: true} = window
  end

  test "an unchanged figure moves its time on and is sampled every five minutes" do
    for minute <- [0, 1, 2, 6] do
      Usage.record(
        reading("codex", "app_server", DateTime.add(@now, minute * 60), [window("five_hour", 10)])
      )
    end

    Usage.record(
      reading("codex", "app_server", DateTime.add(@now, 7 * 60), [window("five_hour", 11)])
    )

    assert %{{"codex", "five_hour"} => %{observed_at: seen}} = shown(DateTime.add(@now, 480))
    assert DateTime.compare(seen, DateTime.add(@now, 7 * 60)) == :eq

    minutes =
      Repo.all(from s in Sample, select: s.observed_at, order_by: s.observed_at)
      |> Enum.map(&div(DateTime.diff(&1, @now), 60))

    assert minutes == [0, 6, 7]
  end

  test "each account or plan is a generation of its own in the samples" do
    Usage.record(
      reading("codex", "app_server", @now, [window("five_hour", 10)], %{
        account: "a",
        plan: "Plus"
      })
    )

    Usage.record(
      reading("codex", "app_server", DateTime.add(@now, 60), [window("five_hour", 2)], %{
        account: "b",
        plan: "Plus"
      })
    )

    Usage.record(
      reading("codex", "app_server", DateTime.add(@now, 120), [window("five_hour", 3)], %{
        account: "b",
        plan: "Pro"
      })
    )

    assert Repo.all(
             from s in Sample,
               select: {s.account, s.generation, s.percent},
               order_by: s.observed_at
           ) == [{"a", 0, 10.0}, {"b", 1, 2.0}, {"b", 2, 3.0}]
  end

  test "a status line the new account wrote before the change was noticed is kept" do
    switched = ~U[2026-12-11 11:00:00Z]

    Usage.record(
      reading(
        "claude-code",
        "usage_api",
        ~U[2026-12-11 10:00:00Z],
        [window("model:fable:10080", 9)],
        %{
          account: "a",
          plan: "Max"
        }
      )
    )

    # The new sign-in was written at 11:00 and noticed at the next check.
    Usage.record(
      reading("claude-code", "usage_api", DateTime.utc_now(), [window("model:fable:10080", 1)], %{
        account: "b",
        plan: "Max",
        account_since: switched
      })
    )

    Usage.record(
      reading("claude-code", "status_line", ~U[2026-12-11 10:59:00Z], [window("seven_day", 70)])
    )

    refute Map.has_key?(shown(), {"claude-code", "seven_day"})

    Usage.record(
      reading("claude-code", "status_line", ~U[2026-12-11 11:05:00Z], [window("seven_day", 4)])
    )

    assert %{{"claude-code", "seven_day"} => %{percent: 4.0}} = shown()
  end

  test "says when there is no jq, on the panel's rows and to Joseph" do
    config = Application.get_env(:joseph, :usage)
    Application.put_env(:joseph, :usage, Keyword.put(config, :jq, nil))
    on_exit(fn -> Application.put_env(:joseph, :usage, config) end)

    assert [%{harness: "claude-code", annotations: [%{kind: :no_jq, message: message}]}] =
             Usage.current(@now)

    assert message =~ "jq is not on the server's PATH"

    assert %{harnesses: [%{harness: "claude-code", annotations: [%{kind: :no_jq}]}]} =
             Usage.for_agent(@now)
  end

  @tag :tmp_dir
  test "the next time Anthropic may be asked outlives a restart of the collector",
       %{tmp_dir: dir} do
    Req.Test.stub(Joseph.Usage.ClaudeApi, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "3600")
      |> Plug.Conn.send_resp(429, "{}")
    end)

    assert Collector.first_api_poll() == :timer.seconds(10)

    # No sign-in: no request, but the floor is still kept.
    missing = Path.join(dir, "missing.json")

    assert Collector.poll_claude_api(:timer.minutes(15), credentials: missing) ==
             :timer.minutes(15)

    assert_in_delta Collector.first_api_poll(), :timer.minutes(15), 2_000

    path = Path.join(dir, ".credentials.json")
    File.write!(path, Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => "t"}}))

    assert Collector.poll_claude_api(:timer.minutes(15), credentials: path) == :timer.hours(1)
    assert_in_delta Collector.first_api_poll(), :timer.hours(1), 2_000
  end

  test "a reading that cannot be recorded is logged and passed over" do
    bad =
      {:ok,
       reading("codex", "app_server", @now, [%{window: "five_hour", label: "x", percent: nil}])}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Collector.collect("codex", "app_server", fn -> bad end) == bad
      end)

    assert log =~ "Usage could not be recorded (ArithmeticError)"
    assert shown() == %{}
  end

  test "get_usage gives Joseph the rows" do
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    now = DateTime.utc_now()
    resets = DateTime.add(now, 3600) |> DateTime.truncate(:second)

    Usage.record(
      reading("codex", "app_server", now, [window("five_hour", 42, resets)], %{
        account: "c",
        plan: "Plus",
        allowed: false
      })
    )

    assert {:ok, result} = Tools.call(coordinator, "get_usage", %{})
    result = result |> Jason.encode!() |> Jason.decode!()

    assert [
             %{
               "harness" => "codex",
               "window" => "five_hour",
               "percent" => 42.0,
               "state" => "current",
               "age_minutes" => 0,
               "resets_at" => resets_at
             }
           ] = result["rows"]

    assert resets_at == DateTime.to_iso8601(resets)

    assert [
             %{
               "harness" => "codex",
               "plan" => "Plus",
               "annotations" => [%{"kind" => "not_allowed"}]
             }
           ] = result["harnesses"]

    refute Jason.encode!(result) =~ ~s("c")
  end
end
