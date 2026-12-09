defmodule Joseph.ScheduleModelEffortTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Preferences
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp create(coordinator, args) do
    Tools.call(
      coordinator,
      "create_schedule",
      Map.merge(%{"prompt" => "Do the thing.", "every" => "1h"}, args)
    )
  end

  defp path(id), do: Path.join([Paths.get(:vault), "schedules", id <> ".md"])

  # Fires every schedule that is due an hour and a minute from now, and
  # gives back the task each one started, as get_task shows it.
  defp fire(coordinator) do
    later = DateTime.add(DateTime.utc_now(), 3660, :second)

    for {id, "started"} <- Scheduler.run(later), into: %{} do
      [task] = for t <- Tasks.list_tasks(), t.origin == "schedule/" <> id, do: t
      {:ok, %{task: shown}} = Tools.call(coordinator, "get_task", %{"task_id" => task.id})
      {id, shown}
    end
  end

  describe "create_schedule" do
    test "keeps a model and effort, and shows them", %{coordinator: coordinator} do
      assert {:ok, %{schedule: shown}} =
               create(coordinator, %{"id" => "deps", "model" => "opus", "effort" => "high"})

      assert shown.model == "opus"
      assert shown.effort == "high"
      assert %{model: "opus", effort: "high"} = Schedules.get("deps")
      assert File.read!(path("deps")) =~ ~s(model: "opus"\neffort: "high")
    end

    test "without them, keeps none", %{coordinator: coordinator} do
      assert {:ok, %{schedule: shown}} = create(coordinator, %{"id" => "deps"})

      assert shown.model == nil
      assert shown.effort == nil
      refute File.read!(path("deps")) =~ "model"
    end

    test "refuses a model or effort the harness does not take, and makes nothing",
         %{coordinator: coordinator} do
      assert {:error, message} = create(coordinator, %{"id" => "deps", "model" => "gpt-9"})
      assert message =~ "nothing was made"
      assert message =~ "no model called gpt-9"
      assert message =~ "Models: fable, opus, sonnet, haiku"

      assert {:error, message} = create(coordinator, %{"id" => "deps", "effort" => "extreme"})
      assert message =~ "no effort level called extreme"
      assert message =~ "Effort levels: low, medium, high, xhigh, max"

      assert {:error, message} =
               create(coordinator, %{
                 "id" => "deps",
                 "harness" => "nonesuch",
                 "model" => "opus"
               })

      assert message =~ "no harness called nonesuch"

      assert Schedules.list() == []
      refute File.exists?(path("deps"))
    end

    test "refuses them with send-to-session", %{coordinator: coordinator} do
      assert {:error, message} =
               create(coordinator, %{
                 "id" => "remind",
                 "action" => "send-to-session",
                 "session" => "coordinator",
                 "effort" => "low"
               })

      assert message =~ "effort only goes with action: new-session"
      assert Schedules.list() == []
    end

    test "with replace, sets, changes and clears them", %{coordinator: coordinator} do
      {:ok, _} = create(coordinator, %{"id" => "deps"})

      replace = fn args ->
        create(coordinator, Map.merge(%{"id" => "deps", "replace" => true}, args))
      end

      assert {:ok, _} = replace.(%{"model" => "sonnet", "effort" => "low"})
      assert %{model: "sonnet", effort: "low"} = Schedules.get("deps")

      assert {:ok, _} = replace.(%{"model" => "claude-opus-5-5", "effort" => "max"})
      assert %{model: "claude-opus-5-5", effort: "max"} = Schedules.get("deps")

      # A refused replace leaves the schedule as it was.
      before = File.read!(path("deps"))
      assert {:error, _} = replace.(%{"model" => "opus", "effort" => "eleven"})
      assert File.read!(path("deps")) == before
      assert %{model: "claude-opus-5-5", effort: "max"} = Schedules.get("deps")

      # Left out of a replace, they are cleared.
      assert {:ok, %{schedule: %{model: nil, effort: nil}}} = replace.(%{})
      assert %{model: nil, effort: nil} = Schedules.get("deps")
    end
  end

  describe "a firing" do
    test "starts its task with the schedule's model and effort, over the defaults",
         %{coordinator: coordinator} do
      {:ok, _} = Preferences.put(:tasks, %{model: "sonnet", effort: "low"})

      {:ok, _} = create(coordinator, %{"id" => "chosen", "model" => "opus", "effort" => "high"})
      {:ok, _} = create(coordinator, %{"id" => "plain"})
      {:ok, _} = create(coordinator, %{"id" => "harness", "model" => "default"})

      tasks = fire(coordinator)

      assert %{model: "opus", effort: "high"} = tasks["chosen"]
      assert %{model: "sonnet", effort: "low"} = tasks["plain"]
      # default leaves the model to the harness, as it does for start_task.
      assert %{model: "default", effort: "low"} = tasks["harness"]
    end

    test "that the harness has since stopped taking fails and says why",
         %{coordinator: coordinator} do
      File.mkdir_p!(Path.dirname(path("odd")))
      File.write!(path("odd"), "---\nevery: 1h\nmodel: gpt-9\n---\nDo the thing.\n")
      Schedules.reload()
      Scheduler.plan()

      assert [%{problem: problem}] = Schedules.overview()
      assert problem =~ "no model called gpt-9"

      later = DateTime.add(DateTime.utc_now(), 3660, :second)
      assert Scheduler.run(later) == [{"odd", "failed"}]
      assert Tasks.list_tasks() == []
      _ = coordinator
    end
  end

  describe "list_schedules" do
    test "gives each schedule's model and effort, null when not set",
         %{coordinator: coordinator} do
      {:ok, _} =
        create(coordinator, %{"id" => "chosen", "model" => "haiku", "effort" => "medium"})

      {:ok, _} = create(coordinator, %{"id" => "plain"})

      assert {:ok, %{schedules: [chosen, plain]}} =
               Tools.call(coordinator, "list_schedules", %{})

      assert %{id: "chosen", model: "haiku", effort: "medium", problem: nil} = chosen
      assert %{id: "plain", model: nil, effort: nil, problem: nil} = plain
    end
  end

  describe "a file written before schedules had a model and effort" do
    test "loads unchanged and fires with the defaults", %{coordinator: coordinator} do
      text = """
      ---
      every: 1h
      harness: claude-code
      overlap: skip
      ---
      Do the thing.
      """

      File.mkdir_p!(Path.dirname(path("old")))
      File.write!(path("old"), text)
      Schedules.reload()
      Scheduler.plan()

      assert %{model: nil, effort: nil, harness: "claude-code"} = Schedules.get("old")
      assert Schedules.problems() == %{}

      {:ok, policy} = Preferences.policy()
      assert %{"old" => task} = fire(coordinator)
      assert task.model == (policy.default_model || "default")
      assert task.effort == (policy.default_effort || "default")
      assert File.read!(path("old")) == text
    end
  end
end
