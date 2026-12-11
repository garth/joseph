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

    Usage.record("claude-code", "status_line", %{
      observed_at: DateTime.add(now, -5, :minute),
      readings: [
        %{
          key: "seven_day",
          label: "Weekly",
          window_minutes: 10_080,
          used_percent: 65.0,
          resets_at: DateTime.add(now, 2, :day)
        }
      ]
    })

    Usage.record("claude-code", "usage_cache", %{
      observed_at: DateTime.add(now, -3, :hour),
      plan: "Ultra",
      readings: [
        %{
          key: "seven_day:fable",
          label: "Weekly · Fable",
          model: "fable",
          window_minutes: 10_080,
          used_percent: 98.1,
          resets_at: DateTime.add(now, 2, :day)
        }
      ]
    })

    Usage.record("codex", "app_server", %{
      observed_at: now,
      plan: "plus",
      allowed: false,
      readings: [
        %{
          key: "five_hour",
          label: "5-hour",
          window_minutes: 300,
          used_percent: 12.0,
          resets_at: DateTime.add(now, 1, :hour)
        }
      ]
    })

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

    assert %{
             "harness" => "codex",
             "plan" => "plus",
             "ordinary_usage_allowed" => false,
             "windows" => [%{"window" => "five_hour", "state" => "current"}]
           } = codex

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

  # Review 2: the tool called any old figure the least that is used, even
  # one with no reset, whose window may have reset since.
  test "the tool calls a figure the least used only when its reset is known",
       %{coordinator: coordinator} do
    tool = Enum.find(Joseph.MCP.Tools.list(coordinator), &(&1.name == "get_usage"))
    refute tool.description =~ "so an old figure is the least that is used"
    assert tool.description =~ "state current: the reset is known"
    assert tool.description =~ "state uncertain: no reset is known"
    assert tool.description =~ "ordinary_usage_allowed false"
  end

  test "a refresh says which sources it could not read", %{coordinator: coordinator} do
    harnesses = Application.get_env(:joseph, :harnesses)
    codex = Application.get_env(:joseph, Joseph.Harness.Codex)
    home = Path.join(System.tmp_dir!(), "joseph-usage-tool-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :harnesses, %{"codex" => Joseph.Harness.Codex})

    Application.put_env(
      :joseph,
      Joseph.Harness.Codex,
      Keyword.merge(codex || [], command: "/nowhere/codex", home: home)
    )

    on_exit(fn ->
      Application.put_env(:joseph, :harnesses, harnesses)

      if codex,
        do: Application.put_env(:joseph, Joseph.Harness.Codex, codex),
        else: Application.delete_env(:joseph, Joseph.Harness.Codex)
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{"result" => %{"structuredContent" => usage}} =
               call_tool(coordinator, "get_usage", %{refresh: true})

      assert %{
               "refresh_failed" => [
                 %{"harness" => "codex", "source" => "app_server", "error" => "codex_not_found"}
               ],
               "harnesses" => [%{"source_errors" => [%{"source" => "app_server"}]}]
             } = usage
    end)
  end
end
