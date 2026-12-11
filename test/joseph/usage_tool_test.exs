defmodule Joseph.UsageToolTest do
  @moduledoc "The get_usage tool, which is Joseph's view of the plans' allowances."

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Protocol
  alias Joseph.Usage

  setup do
    stop_sessions_on_exit()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id})
    %{coordinator: coordinator, worker: worker}
  end

  defp call_tool(caller, name, arguments) do
    %{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: name, arguments: arguments}}
    |> Jason.encode!()
    |> Protocol.handle_line(caller)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end

  test "gives Joseph each harness's windows, with resets, ages and sources",
       %{coordinator: coordinator} do
    now = DateTime.utc_now()

    Usage.record("claude-code", [
      %{
        key: "seven_day",
        label: "Weekly",
        window_minutes: 10_080,
        used_percent: 65.0,
        resets_at: DateTime.add(now, 2, :day),
        observed_at: DateTime.add(now, -5, :minute),
        source: "status_line",
        plan: "Ultra"
      },
      %{
        key: "seven_day:fable",
        label: "Weekly · Fable",
        model: "fable",
        window_minutes: 10_080,
        used_percent: 98.1,
        resets_at: DateTime.add(now, 2, :day),
        observed_at: DateTime.add(now, -3, :hour),
        source: "usage_cache"
      }
    ])

    Usage.record("codex", [
      %{
        key: "five_hour",
        label: "5-hour",
        window_minutes: 300,
        used_percent: 12.0,
        resets_at: DateTime.add(now, 1, :hour),
        observed_at: now,
        source: "app_server",
        plan: "plus"
      }
    ])

    assert %{"result" => %{"isError" => false, "structuredContent" => usage}} =
             call_tool(coordinator, "get_usage", %{})

    assert %{"now" => _, "harnesses" => [claude, codex], "sources" => sources} = usage

    assert %{"harness" => "claude-code", "plan" => "Ultra", "windows" => [weekly, fable]} = claude

    assert %{
             "window" => "seven_day",
             "used_percent" => 65.0,
             "left_percent" => 35.0,
             "age_minutes" => 5,
             "source" => "status_line"
           } = weekly

    assert weekly["resets_in_minutes"] in 2878..2880
    assert {:ok, _at, 0} = DateTime.from_iso8601(weekly["resets_at"])

    assert %{"window" => "seven_day:fable", "model" => "fable", "used_percent" => 98.1} = fable
    assert fable["age_minutes"] == 180

    assert %{"harness" => "codex", "plan" => "plus", "windows" => [%{"window" => "five_hour"}]} =
             codex

    assert Map.keys(sources) == ["app_server", "status_line", "usage_cache"]
  end

  test "answers with no figures when none have been seen, and takes refresh",
       %{coordinator: coordinator} do
    assert %{"result" => %{"isError" => false, "structuredContent" => usage}} =
             call_tool(coordinator, "get_usage", %{refresh: true})

    assert %{"harnesses" => [%{"harness" => "claude-code", "windows" => []}], "sources" => %{}} =
             usage
  end

  test "is not a worker's tool", %{worker: worker} do
    assert %{"error" => %{"code" => -32_602}} = call_tool(worker, "get_usage", %{})
  end

  test "Joseph's instructions say what it is for" do
    assert Joseph.Coordinator.instructions() =~ "get_usage says how much of each"
  end

  test "Joseph is told not to send on a task whose harness said the limit was reached" do
    text = Joseph.Coordinator.instructions() |> String.replace(~r/\s+/, " ")
    assert text =~ "If hit.reached is true, the harness said the limit was reached"
    assert text =~ "Only when hit.reached is false and no window is near full"
  end

  test "the tool promises nothing about how new the figures are", %{coordinator: coordinator} do
    tool = Enum.find(Joseph.MCP.Tools.list(coordinator), &(&1.name == "get_usage"))
    refute tool.description =~ "at most a few minutes"
    assert tool.description =~ "look at age_minutes"
  end
end
