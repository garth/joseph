defmodule Joseph.ScheduleModelEffortTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Preferences
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler
  alias Joseph.Tasks

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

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

      # Left out of a replace, they are kept, while other keys go back to
      # their defaults.
      assert {:ok, _} = replace.(%{"overlap" => "parallel"})
      assert %{overlap: "parallel"} = Schedules.get("deps")

      assert {:ok, %{schedule: %{model: "claude-opus-5-5", effort: "max", overlap: "skip"}}} =
               replace.(%{})

      assert %{model: "claude-opus-5-5", effort: "max", overlap: "skip"} = Schedules.get("deps")

      # One can be changed and the other kept.
      assert {:ok, _} = replace.(%{"effort" => "low"})
      assert %{model: "claude-opus-5-5", effort: "low"} = Schedules.get("deps")

      # The word default is a value, kept like any other.
      assert {:ok, _} = replace.(%{"model" => "default"})
      assert {:ok, _} = replace.(%{})
      assert %{model: "default", effort: "low"} = Schedules.get("deps")

      # Only null clears them, one at a time or both.
      assert {:ok, %{schedule: %{model: nil, effort: "low"}}} = replace.(%{"model" => nil})
      assert %{model: nil, effort: "low"} = Schedules.get("deps")

      assert {:ok, _} = replace.(%{"model" => "opus"})
      assert {:ok, _} = replace.(%{"model" => nil, "effort" => nil})
      assert %{model: nil, effort: nil} = Schedules.get("deps")
      refute File.read!(path("deps")) =~ "model"
      refute File.read!(path("deps")) =~ "effort"
    end

    test "null in a JSON-RPC line reaches the tool as null, and clears",
         %{coordinator: coordinator} do
      {:ok, _} = create(coordinator, %{"id" => "deps", "model" => "opus", "effort" => "high"})

      line =
        ~s({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_schedule",) <>
          ~s("arguments":{"id":"deps","prompt":"Do the thing.","every":"1h",) <>
          ~s("replace":true,"model":null}}})

      reply = line |> Joseph.MCP.Protocol.handle_line(coordinator) |> IO.iodata_to_binary()
      assert %{"result" => %{"isError" => false}} = Jason.decode!(reply)
      assert %{model: nil, effort: "high"} = Schedules.get("deps")
    end

    test "null on a new schedule stores nothing", %{coordinator: coordinator} do
      assert {:ok, _} = create(coordinator, %{"id" => "deps", "model" => nil, "effort" => nil})
      assert %{model: nil, effort: nil} = Schedules.get("deps")
      refute File.read!(path("deps")) =~ "model"
    end

    test "a replace that makes it send a message drops the kept values",
         %{coordinator: coordinator} do
      {:ok, _} = create(coordinator, %{"id" => "deps", "model" => "opus", "effort" => "high"})

      assert {:ok, %{schedule: shown}} =
               create(coordinator, %{
                 "id" => "deps",
                 "replace" => true,
                 "action" => "send-to-session",
                 "session" => "coordinator"
               })

      assert %{action: "send-to-session", model: nil, effort: nil} = shown
      assert %{action: "send-to-session", model: nil, effort: nil} = Schedules.get("deps")

      # Named in the call, they are still refused with send-to-session.
      assert {:error, message} =
               create(coordinator, %{
                 "id" => "deps",
                 "replace" => true,
                 "action" => "send-to-session",
                 "session" => "coordinator",
                 "model" => "opus"
               })

      assert message =~ "model only goes with action: new-session"

      # Back to new-session, nothing is brought back.
      assert {:ok, _} = create(coordinator, %{"id" => "deps", "replace" => true})
      assert %{action: "new-session", model: nil, effort: nil} = Schedules.get("deps")
    end

    test "a kept value the new harness does not take is refused, naming it",
         %{coordinator: coordinator} do
      # A harness that takes no model and no effort level.
      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "plain", Joseph.Harness.Bare))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      {:ok, _} = create(coordinator, %{"id" => "deps", "model" => "opus", "effort" => "high"})
      before = File.read!(path("deps"))

      assert {:error, message} =
               create(coordinator, %{"id" => "deps", "replace" => true, "harness" => "plain"})

      assert message =~ "nothing was changed"
      assert message =~ "the schedule has model opus, which a replace keeps"
      assert message =~ "or model null to clear it"
      assert File.read!(path("deps")) == before

      # Cleared, or given a value the harness takes, the replace goes through.
      assert {:ok, _} =
               create(coordinator, %{
                 "id" => "deps",
                 "replace" => true,
                 "harness" => "plain",
                 "model" => nil,
                 "effort" => nil
               })

      assert %{harness: "plain", model: nil, effort: nil} = Schedules.get("deps")
    end

    test "pausing or moving a schedule on the page keeps them", %{coordinator: coordinator} do
      {:ok, _} =
        create(coordinator, %{
          "id" => "deps",
          "every" => nil,
          "when" => "0 7 * * MON",
          "time_zone" => "Europe/London",
          "model" => "opus",
          "effort" => "high"
        })

      assert {:ok, _} = Schedules.set("deps", "paused", true)
      assert {:ok, _} = Schedules.set("deps", "tz", "America/Toronto")

      assert %{model: "opus", effort: "high", paused: true, tz: "America/Toronto"} =
               Schedules.get("deps")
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
    test "gives each schedule's model and effort, and leaves them out when not set",
         %{coordinator: coordinator} do
      {:ok, _} =
        create(coordinator, %{"id" => "chosen", "model" => "haiku", "effort" => "medium"})

      {:ok, _} = create(coordinator, %{"id" => "plain"})

      assert {:ok, %{schedules: [chosen, plain]}} =
               Tools.call(coordinator, "list_schedules", %{})

      assert %{id: "chosen", model: "haiku", effort: "medium"} = chosen
      assert %{id: "plain"} = plain

      for key <- [:problem, :model, :effort], do: refute(Map.has_key?(plain, key))
      refute Map.has_key?(chosen, :problem)

      # get_schedule gives every field, null or not.
      assert {:ok, %{schedule: %{model: nil, effort: nil, problem: nil}}} =
               Tools.call(coordinator, "get_schedule", %{"id" => "plain"})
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
