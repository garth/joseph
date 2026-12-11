defmodule Joseph.Usage.ClaudeCodeTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.ClaudeCode

  @fixtures Path.expand("../../support/fixtures/usage", __DIR__)
  @seen ~U[2026-12-11 07:00:36Z]

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "joseph-usage-cc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "the status line" do
    test "gives the five-hour and the weekly window" do
      assert {:ok, [five_hour, weekly]} =
               ClaudeCode.status_line(fixture("status_line.json"), @seen)

      assert five_hour == %{
               key: "five_hour",
               label: "5-hour",
               model: nil,
               window_minutes: 300,
               used_percent: 23.5,
               resets_at: ~U[2026-12-11 12:00:00Z],
               observed_at: @seen,
               source: "status_line",
               plan: nil
             }

      assert %{key: "seven_day", label: "Weekly", used_percent: 65.0, window_minutes: 10_080} =
               weekly

      assert weekly.resets_at == ~U[2026-12-14 02:00:00Z]
    end

    test "leaves out a window Claude Code left out" do
      input = update_in(fixture("status_line.json")["rate_limits"], &Map.delete(&1, "five_hour"))
      assert {:ok, [%{key: "seven_day"}]} = ClaudeCode.status_line(input, @seen)
    end

    test "has nothing before the first reply and for an account with no subscription" do
      input = Map.delete(fixture("status_line.json"), "rate_limits")
      assert ClaudeCode.status_line(input, @seen) == :none
      assert ClaudeCode.status_line(%{"rate_limits" => nil}, @seen) == :none
    end

    test "passes over a window whose shape it does not know" do
      input = %{"rate_limits" => %{"five_hour" => "soon", "seven_day" => %{"resets_at" => 1}}}
      assert ClaudeCode.status_line(input, @seen) == {:ok, []}
    end

    test "the newest file that has the limits is the one read" do
      runtime = tmp_dir()

      for {session, age, content} <- [
            {"old", 300, fixture("status_line.json")},
            {"new", 60,
             put_in(
               fixture("status_line.json")["rate_limits"]["seven_day"]["used_percentage"],
               71
             )},
            # A session that has had no reply yet has no limits to give.
            {"newest", 5, Map.delete(fixture("status_line.json"), "rate_limits")}
          ] do
        dir = Path.join(runtime, session)
        File.mkdir_p!(dir)
        path = Path.join(dir, ClaudeCode.status_file())
        File.write!(path, Jason.encode!(content))
        File.touch!(path, System.os_time(:second) - age)
      end

      assert %{readings: readings, observed_at: observed_at, replaces: []} =
               ClaudeCode.read_status_lines(runtime)

      assert %{used_percent: 71.0} = Enum.find(readings, &(&1.key == "seven_day"))
      assert_in_delta DateTime.diff(DateTime.utc_now(), observed_at), 60, 5
    end

    test "no file, or one that is not JSON, gives nothing" do
      runtime = tmp_dir()
      assert ClaudeCode.read_status_lines(runtime) == nil

      File.mkdir_p!(Path.join(runtime, "s"))
      File.write!(Path.join([runtime, "s", ClaudeCode.status_file()]), "{\"rate_lim")
      assert ClaudeCode.read_status_lines(runtime) == nil
    end

    test "the command saves what it is given and prints nothing" do
      dir = Path.join(tmp_dir(), "it's here")
      File.mkdir_p!(dir)
      input = Path.join(dir, "input")
      File.write!(input, ~s({"rate_limits":{}}))

      {output, 0} =
        System.cmd("sh", [
          "-c",
          "{ " <> ClaudeCode.status_line_command(dir) <> "; } < \"$0\"",
          input
        ])

      assert output == ""
      assert File.read!(Path.join(dir, ClaudeCode.status_file())) == ~s({"rate_limits":{}})
      assert File.ls!(dir) |> Enum.sort() == ["input", ClaudeCode.status_file()]
    end
  end

  describe "the usage cache" do
    test "gives the weekly window and the limit for one model, with when it was fetched" do
      assert {:ok, [weekly, fable], observed_at} = ClaudeCode.cache(fixture("claude.json"))

      assert observed_at == DateTime.from_unix!(1_796_961_374_029, :millisecond)

      assert weekly == %{
               key: "seven_day",
               label: "Weekly",
               model: nil,
               window_minutes: 10_080,
               used_percent: 61.5,
               resets_at: ~U[2026-12-14 02:00:00Z],
               observed_at: observed_at,
               source: "usage_cache",
               plan: "Ultra"
             }

      assert %{
               key: "seven_day:fable",
               label: "Weekly · Fable",
               model: "fable",
               used_percent: 98.1,
               window_minutes: 10_080
             } = fable
    end

    test "reads the windows Claude Code names outright, such as the weekly one for Opus" do
      state =
        put_in(fixture("claude.json")["cachedUsageUtilization"]["utilization"], %{
          "five_hour" => %{"utilization" => 40, "resets_at" => "2026-12-11T12:00:00+00:00"},
          "seven_day_opus" => %{"utilization" => 80, "resets_at" => nil}
        })

      assert {:ok, [five_hour, opus], _at} = ClaudeCode.cache(state)

      assert %{key: "five_hour", used_percent: 40.0, resets_at: ~U[2026-12-11 12:00:00Z]} =
               five_hour

      assert %{key: "seven_day:opus", model: "opus", used_percent: 80.0, resets_at: nil} = opus
    end

    test "a session limit in the list is the five-hour window" do
      state =
        put_in(fixture("claude.json")["cachedUsageUtilization"]["utilization"]["limits"], [
          %{"kind" => "session", "group" => "session", "percent" => 12, "resets_at" => nil},
          %{"kind" => "monthly_spend", "percent" => 3},
          %{"percent" => 50},
          "nonsense"
        ])

      assert {:ok, readings, _at} = ClaudeCode.cache(state)

      assert [{"five_hour", 12.0}, {"monthly_spend", 3.0}, {"seven_day", 61.5}] ==
               Enum.map(readings, &{&1.key, &1.used_percent})

      assert Enum.find(readings, &(&1.key == "monthly_spend")).label == "Monthly spend"
    end

    test "a cache for another account is not used" do
      state = put_in(fixture("claude.json")["oauthAccount"]["accountUuid"], "someone-else")
      assert ClaudeCode.cache(state) == :none
    end

    test "a state file with no cache, or one of another shape, gives nothing" do
      assert ClaudeCode.cache(%{"numStartups" => 3}) == :none
      assert ClaudeCode.cache(%{"cachedUsageUtilization" => %{"fetchedAtMs" => "x"}}) == :none
      assert ClaudeCode.cache(%{"cachedUsageUtilization" => [1, 2]}) == :none

      assert {:ok, [], _at} =
               ClaudeCode.cache(%{
                 "cachedUsageUtilization" => %{"fetchedAtMs" => 1, "utilization" => %{"x" => 1}}
               })
    end

    test "is read from the state file, and replaces what the cache gave before" do
      dir = tmp_dir()
      path = Path.join(dir, ".claude.json")
      File.cp!(Path.join(@fixtures, "claude.json"), path)

      assert %{readings: [_, _], replaces: ["usage_cache"]} = ClaudeCode.read_cache(path)
      assert ClaudeCode.read_cache(Path.join(dir, "missing.json")) == nil
    end
  end
end
