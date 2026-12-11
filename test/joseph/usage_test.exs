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
        [window("model:fable", 90)],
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
        [window("model:fable", 3)],
        %{
          account: "a",
          plan: "Max"
        }
      )
    )

    assert [claude, codex] = Usage.current(@now)
    assert claude.plan == "Max"
    assert claude.annotations == []
    assert [%{window: "model:fable", percent: 3.0}] = claude.windows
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
