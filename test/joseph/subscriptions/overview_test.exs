defmodule Joseph.Subscriptions.OverviewTest do
  # How each subscription stands, as Joseph reads it with list_subscriptions.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers
  import Joseph.VaultHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions
  alias Joseph.Subscriptions.{Start, Starter, Subscription}
  alias Joseph.Tasks
  alias Joseph.Vault

  @t0 ~U[2027-03-01 12:00:00Z]

  # The vault, and the subscriptions in it, are this test's own.
  setup :own_vault

  setup do
    stop_sessions_on_exit()
    before = Application.get_env(:joseph, :subscriptions)

    Application.put_env(
      :joseph,
      :subscriptions,
      Keyword.put(before, :topics, ["example/scale/#", "example/power"])
    )

    on_exit(fn ->
      Application.put_env(:joseph, :subscriptions, before)
      Store.reload(Joseph.Subscriptions.Store)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    starter = start_supervised!({Starter, name: nil, timers: false})
    %{coordinator: coordinator, starter: starter}
  end

  @scale "topic: example/scale/+/reading\naction: new-session\nrate: 2/h\nreport: silent-unless-attention\n"

  defp write(id, front_matter, text \\ "Import the new readings.") do
    dir = Vault.location(:subscriptions)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, id <> ".md"), "---\n#{front_matter}---\n#{text}\n")
    Store.reload(Joseph.Subscriptions.Store)
    Enum.find(Subscriptions.list(), &(&1.id == id))
  end

  defp reading(starter, %Subscription{} = sub, payload, minutes \\ 0) do
    at = DateTime.add(@t0, minutes, :minute)
    message = %{topic: "example/scale/kitchen/reading", payload: payload}
    :ok = Starter.deliver(starter, sub, message, at)
    :ok = Starter.flush(starter, at)
  end

  defp state(id, minutes \\ 0, broker \\ "connected") do
    overview = Subscriptions.overview(DateTime.add(@t0, minutes, :minute), broker)
    Enum.find(overview, &(&1.id == id))
  end

  test "a subscription that has started nothing is ok, with its settings" do
    write("scale", @scale)

    assert state("scale") == %{
             id: "scale",
             action: "new-session",
             topics: ["example/scale/+/reading"],
             rate: "2/h",
             report: "silent-unless-attention",
             state: "ok",
             last: nil
           }
  end

  test "paused, a topic that is not allowed and a broker that is away are states of their own" do
    write("scale", @scale <> "paused: true\n")
    write("other", "topic: example/elsewhere\naction: new-session\n")
    write("power", "topic: example/power\naction: notify\nformat: nut\n", "")

    assert %{state: "paused"} = state("scale")
    assert %{state: "topic_not_allowed"} = state("other")
    assert %{state: "ok", action: "notify", report: nil, last: nil} = state("power")
    assert %{state: "broker_away"} = state("power", 0, "away")
    # Paused is said first: it is why nothing would come anyway.
    assert %{state: "paused"} = state("scale", 0, "away")
  end

  test "the last start is given with its task", %{starter: starter} do
    sub = write("scale", @scale)
    reading(starter, sub, "80.5")
    assert [task] = Tasks.list_tasks()

    assert %{state: "ok", last: last} = state("scale")

    assert last == %{
             at: "2027-03-01T12:00:00Z",
             result: "started",
             messages: 1,
             error: nil,
             task: %{id: task.id, name: "scale", status: task.status}
           }

    {:ok, _} = Tasks.fail_task(task, %{reason: "the import broke"})
    assert %{state: "task_failed", last: %{task: %{status: "failed"}}} = state("scale")
  end

  test "limited lasts for as long as the hour is used up", %{starter: starter} do
    sub = write("scale", @scale)

    capture_log(fn ->
      for n <- 0..2, do: reading(starter, sub, "8#{n}", n)
    end)

    assert %{state: "limited", last: %{result: "limited", messages: 1}} = state("scale", 3)
    assert %{state: "limited"} = state("scale", 59)
    # The first start is an hour old: a message would start a task again.
    assert %{state: "ok", last: %{result: "limited"}} = state("scale", 61)
  end

  test "failed is the state after a start that failed, until one works", %{starter: starter} do
    broken = write("scale", @scale <> "workspace: { type: repo, repo: nowhere }\n")
    capture_log(fn -> reading(starter, broken, "80") end)

    assert %{state: "failed", last: %{result: "failed", error: error, task: nil}} = state("scale")
    assert error =~ "nowhere"

    mended = write("scale", @scale)
    reading(starter, mended, "81", 1)
    assert %{state: "ok", last: %{result: "started"}} = state("scale", 1)
  end

  test "a start that was begun and never finished reads as failed after a minute" do
    write("scale", @scale)
    Start.begin("scale", %{}, 1, ~U[2027-03-01 12:00:00.000000Z])

    assert %{state: "ok", last: %{result: "starting"}} = state("scale")
    assert %{state: "ok"} = state("scale", 1)
    assert %{state: "failed", last: %{result: "starting", task: nil}} = state("scale", 2)
  end

  describe "a file that changes while its burst waits" do
    defp waiting(starter, sub, payload) do
      message = %{topic: "example/scale/kitchen/reading", payload: payload}
      :ok = Starter.deliver(starter, sub, message, @t0)
    end

    test "starts nothing once it is paused", %{starter: starter} do
      sub = write("scale", @scale)
      waiting(starter, sub, "80.5")
      write("scale", @scale <> "paused: true\n")

      log = capture_log(fn -> Starter.flush(starter, @t0) end)

      assert Tasks.list_tasks() == []
      assert log =~ "Subscription scale is no longer in use; messages dropped: 1"
      assert %{state: "paused", last: nil} = state("scale")
    end

    test "starts nothing once it is deleted, or its topics are no longer allowed",
         %{starter: starter} do
      sub = write("scale", @scale)
      other = write("other", "topic: example/power\naction: new-session\n")
      waiting(starter, sub, "80.5")
      :ok = Starter.deliver(starter, other, %{topic: "example/power", payload: "on"}, @t0)

      File.rm!(Path.join(Vault.location(:subscriptions), "scale.md"))
      write("other", "topic: example/elsewhere\naction: new-session\n")

      capture_log(fn -> Starter.flush(starter, @t0) end)
      assert Tasks.list_tasks() == []
    end

    test "starts its task with the text and the settings it has when the burst ends",
         %{starter: starter} do
      sub = write("scale", @scale)
      waiting(starter, sub, "80.5")
      write("scale", @scale <> "model: sonnet\n", "Import them at once.")
      Starter.flush(starter, @t0)

      assert [%{model: "sonnet"} = task] = Tasks.list_tasks()
      assert [input] = Joseph.Sessions.list_inputs(task.id)
      assert String.starts_with?(input.body, "Import them at once.\n")
    end
  end

  describe "list_subscriptions" do
    test "gives Joseph each subscription's state, the broker and the files with problems",
         %{coordinator: coordinator, starter: starter} do
      sub = write("scale", @scale)
      write("broken", "topic: example/power\naction: send-to-session\n")
      reading(starter, sub, "80.5")
      assert [task] = Tasks.list_tasks()

      assert {:ok, listing} = Tools.call(coordinator, "list_subscriptions", %{})
      assert listing.broker == "none"
      assert %{"broken.md" => [problem]} = listing.problems
      assert problem =~ "not built yet"

      assert [listed] = listing.subscriptions
      # No broker is configured in tests, which is said before anything else.
      assert listed.state == "broker_away"
      assert listed.report == "silent-unless-attention"
      assert listed.rate == "2/h"
      assert listed.last.result == "started"
      assert listed.last.task.id == task.id
      refute Map.has_key?(listed.last, :error)
    end

    test "is not a worker's tool", %{coordinator: coordinator} do
      {:ok, %{task: task}} = Tasks.delegate(coordinator, %{brief: "a brief", name: "worker"})
      assert Tools.call(task, "list_subscriptions", %{}) == :unknown_tool
    end

    test "masks a secret in an error", %{coordinator: coordinator, starter: starter} do
      sub =
        write(
          "scale",
          @scale <> "workspace: { type: repo, repo: \"nowhere password: swordfish\" }\n"
        )

      capture_log(fn -> reading(starter, sub, "80") end)

      assert {:ok, listing} = Tools.call(coordinator, "list_subscriptions", %{})
      assert [%{last: %{error: error}}] = listing.subscriptions
      refute error =~ "swordfish"
    end
  end
end
