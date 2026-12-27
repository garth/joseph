defmodule Joseph.Tasks.ResetsTest do
  @moduledoc """
  A task stopped by a usage limit waits for the reset and is then told to
  carry on, and a new task can be made to wait for one.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks
  alias Joseph.Tasks.Resets
  alias Joseph.Usage

  @harness "claude-code"
  @limit %{
    "error" => "usage_limit_exceeded",
    "last_assistant_message" => "You've hit your usage limit."
  }
  @carry_on "A usage limit stopped your last turn"
  @margin 180

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp start(coordinator, name, more \\ %{}) do
    {:ok, task} =
      Tasks.start_task(coordinator, Map.merge(%{brief: "Do #{name}", name: name}, more))

    id = task.id
    assert_receive {:harness, :start, ^id, _brief}
    task
  end

  defp reports(coordinator) do
    for input <- Sessions.list_inputs(coordinator.id),
        report = Jason.decode!(input.body),
        report["type"] == "turn_failed",
        do: report["payload"]
  end

  defp actions(task, type) do
    for %{type: ^type} = event <- Sessions.list_events(task.id),
        do: event.payload["action"] || event.payload[:action]
  end

  defp session(task), do: Sessions.get_session(task.id)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp later(at, seconds), do: DateTime.add(at, seconds, :second)

  # The usage figures say the allowance is used up until `resets_at`.
  defp used_up(resets_at, model \\ nil) do
    Usage.record(%{
      harness: @harness,
      source: "status_line",
      observed_at: DateTime.utc_now(),
      windows: [
        %{
          window: "five_hour#{model}",
          label: "5 h",
          model: model,
          minutes: 300,
          percent: 100.0,
          resets_at: resets_at
        }
      ]
    })
  end

  # A task that waits until `at`, which the usage figures gave.
  defp waiting(coordinator, name, at, more \\ %{}) do
    task = start(coordinator, name, more)
    :ok = Sessions.signal(task.id, "turn_failed", @limit)
    {:ok, _} = Sessions.limit_wait(task.id, {:until, at, "usage"})
    task
  end

  describe "what counts as a usage limit" do
    test "the limit kinds the adapters give, and nothing about billing, sign-in or the model" do
      for error <- ~w(rate_limit rate_limited usage_limit_exceeded),
          do: assert(Resets.limit_error?(error))

      for error <-
            ["billing_error", "authentication_failed", "unauthorized", "model_not_found"] ++
              ["server_error", "provider.free-limit", nil],
          do: refute(Resets.limit_error?(error))
    end
  end

  describe "from_text/2" do
    @at ~U[2026-12-13 20:00:00Z]

    test "reads a time that names its zone" do
      text = "You've hit your limit · resets 9pm (America/New_York)"
      assert Resets.from_text(text, @at) == ~U[2026-12-14 02:00:00Z]

      assert Resets.from_text("resets Dec 13, 9pm (America/New_York)", @at) ==
               ~U[2026-12-14 02:00:00Z]

      assert Resets.from_text("Limit reached. Resets at 9:30am (Europe/Vienna).", @at) ==
               ~U[2026-12-14 08:30:00Z]
    end

    test "takes a time that has gone by today for tomorrow's" do
      assert Resets.from_text("resets 9pm (America/New_York)", ~U[2026-12-14 03:00:00Z]) ==
               ~U[2026-12-15 02:00:00Z]
    end

    test "reads nothing from a time with no zone, an unknown zone or a far day" do
      codex = "You've hit your usage limit. Upgrade to Pro or try again at 9:15 PM."
      assert Resets.from_text(codex, @at) == nil
      assert Resets.from_text("resets 9pm (Mars/Olympus)", @at) == nil
      assert Resets.from_text("resets Jan 30, 9pm (America/New_York)", @at) == nil
      assert Resets.from_text("resets Dec 12, 9pm (America/New_York)", @at) == nil
      assert Resets.from_text("API Error: Rate limit reached", @at) == nil
      assert Resets.from_text(nil, @at) == nil
    end
  end

  describe "Usage.full_until/3" do
    test "is the reset of a used-up window, and nothing for one with room or one that has reset" do
      now = now()
      assert Usage.full_until(@harness, nil, now) == nil

      used_up(later(now, 3600))
      assert Usage.full_until(@harness, nil, now) == later(now, 3600)
      assert Usage.full_until("codex", nil, now) == nil
      assert Usage.full_until(@harness, nil, later(now, 3601)) == nil
    end

    test "counts a model's own window for that model only" do
      now = now()
      used_up(later(now, 7200), "opus")

      assert Usage.full_until(@harness, "claude-opus-5-5", now) == later(now, 7200)
      assert Usage.full_until(@harness, "claude-sonnet-5", now) == nil
      # A task whose model is not known is taken to be held by it.
      assert Usage.full_until(@harness, nil, now) == later(now, 7200)
    end
  end

  describe "a task whose turn fails on a usage limit" do
    test "waits, and upstream hears once, when the time is known", %{coordinator: coordinator} do
      task = start(coordinator, "report")
      now = now()
      :ok = Sessions.signal(task.id, "turn_failed", @limit)

      assert %Session{status: "idle", attention: nil, wait_for: @harness, wait_until: nil} =
               session(task)

      assert actions(task, "turn_failed") == ["waiting"]
      assert reports(coordinator) == []

      used_up(later(now, 7200))
      Resets.run(now)

      until = later(now, 7200 + @margin)
      assert DateTime.compare(session(task).wait_until, until) == :eq

      assert reports(coordinator) == [
               %{
                 "error" => "usage_limit_exceeded",
                 "message" => "You've hit your usage limit.",
                 "times" => 1,
                 "waits_for" => @harness,
                 "resumes_at" => DateTime.to_iso8601(session(task).wait_until),
                 "basis" => "usage"
               }
             ]

      # Another pass before the time changes nothing and says nothing.
      Resets.run(later(now, 60))
      assert [_one] = reports(coordinator)
      assert actions(task, "limit_wait") == ["waiting"]
      refute_receive {:harness, :send, _, _}, 50
    end

    test "takes the time from the error's text when it names a zone", %{coordinator: coordinator} do
      task = start(coordinator, "text")
      at = %{later(now(), 7200) | second: 0}
      clock = at |> Calendar.strftime("%-I:%M%p") |> String.downcase()

      :ok =
        Sessions.signal(task.id, "turn_failed", %{
          "error" => "rate_limit",
          "last_assistant_message" => "You've hit your limit · resets #{clock} (Etc/UTC)"
        })

      assert DateTime.compare(session(task).wait_until, later(at, @margin)) == :eq
      assert [%{"basis" => "error", "waits_for" => @harness}] = reports(coordinator)
    end

    test "assumes a short pause when no time is known", %{coordinator: coordinator} do
      task = start(coordinator, "guess")
      now = now()
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      Resets.run(now)

      assert DateTime.compare(session(task).wait_until, later(now, 900)) == :eq
      assert [%{"basis" => "assumed"}] = reports(coordinator)
    end

    test "is told to carry on once the limit has reset, and only once",
         %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "carry-on", later(now, 600))

      Resets.run(later(now, 599))
      refute_receive {:harness, :send, _, _}, 50

      Resets.run(later(now, 600))
      assert_receive {:harness, :send, id, text} when id == task.id
      assert text =~ @carry_on
      assert %Session{status: "running", wait_for: nil, wait_until: nil} = session(task)
      assert actions(task, "limit_resumed") == [nil]

      Resets.run(later(now, 700))
      assert {:error, :not_waiting} = Sessions.limit_wait(task.id, :resume)
      refute_receive {:harness, :send, _, _}, 50
      assert [_one] = reports(coordinator)
    end

    test "waits on when the figures show the allowance is still used up",
         %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "moved", later(now, 600))
      used_up(later(now, 3600))

      Resets.run(later(now, 600))

      refute_receive {:harness, :send, _, _}, 50
      assert DateTime.compare(session(task).wait_until, later(now, 3600 + @margin)) == :eq
      assert actions(task, "limit_wait") == ["waiting", "moved"]
      assert [_one] = reports(coordinator)
    end

    test "is reported, and waits no more, when it fails again after the reset",
         %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "again", later(now, 600))
      Resets.run(later(now, 600))
      assert_receive {:harness, :send, _, _}

      :ok = Sessions.signal(task.id, "turn_failed", @limit)

      assert %Session{status: "idle", attention: "turn_failed", wait_for: nil} = session(task)
      assert [_waits, %{"retried" => true, "times" => 2} = again] = reports(coordinator)
      refute Map.has_key?(again, "waits_for")

      # A third failure is only written down.
      :ok = Sessions.signal(task.id, "turn_started")
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      assert actions(task, "turn_failed") == ["waiting", "reported", "noted"]
      assert [_waits, _again] = reports(coordinator)

      Resets.run(later(now, 7200))
      refute_receive {:harness, :send, _, _}, 50
    end

    test "does not carry on by itself after a message from Joseph", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "message", later(now, 600))

      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "Stop there and report.")
      assert_receive {:harness, :send, _, "Stop there and report."}
      assert %Session{wait_for: nil, wait_until: nil} = session(task)
      assert actions(task, "limit_wait") == ["waiting", "cancelled"]

      Resets.run(later(now, 600))
      refute_receive {:harness, :send, _, _}, 50
    end

    test "stays stopped when Joseph calls the wait off", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "called-off", later(now, 600))

      assert {:ok, _} =
               Tools.call(coordinator, "cancel_task", %{"task_id" => task.id, "only_wait" => true})

      assert %Session{status: "idle", attention: "turn_failed", wait_for: nil} = session(task)

      assert {:error, message} =
               Tools.call(coordinator, "cancel_task", %{"task_id" => task.id, "only_wait" => true})

      assert message =~ "does not wait"

      Resets.run(later(now, 600))
      refute_receive {:harness, :send, _, _}, 50
    end

    test "does not carry on once it is cancelled", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "cancelled", later(now, 600))

      {:ok, _} = Tasks.cancel_task(coordinator, task.id)
      assert %Session{status: "cancelled", wait_for: nil} = session(task)

      Resets.run(later(now, 600))
      refute_receive {:harness, :send, _, _}, 50
    end

    test "still carries on after its process has restarted", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "restart", later(now, 600))

      pid = GenServer.whereis(Sessions.Server.via(task.id))
      :sys.get_state(pid)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      Resets.run(later(now, 600))
      assert_receive {:harness, :send, id, text} when id == task.id
      assert text =~ @carry_on

      Resets.run(later(now, 700))
      refute_receive {:harness, :send, _, _}, 50
    end

    for error <- ~w(billing_error authentication_failed unauthorized model_not_found) do
      test "is reported and does not wait when the error is #{error}",
           %{coordinator: coordinator} do
        task = start(coordinator, "other")

        :ok =
          Sessions.signal(task.id, "turn_failed", %{
            "error" => unquote(error),
            "last_assistant_message" => "Not a limit, though it resets 9pm (Etc/UTC)"
          })

        assert %Session{attention: "turn_failed", wait_for: nil} = session(task)
        assert [%{"error" => unquote(error)} = report] = reports(coordinator)
        refute Map.has_key?(report, "waits_for")
      end
    end

    test "of Joseph's own never waits", %{coordinator: coordinator} do
      :ok = Sessions.signal(coordinator.id, "turn_failed", @limit)
      assert %Session{attention: "turn_failed", wait_for: nil} = session(coordinator)
    end
  end

  describe "several tasks that wait for the same reset" do
    test "carry on one after another, the highest priority first", %{coordinator: coordinator} do
      now = now()
      low = waiting(coordinator, "low", later(now, 600))
      high = waiting(coordinator, "high", later(now, 600), %{priority: 5})

      Resets.run(later(now, 600))
      assert_receive {:harness, :send, id, _} when id == high.id
      refute_receive {:harness, :send, _, _}, 50
      assert session(low).wait_for == @harness

      # While the first is in its turn, the other waits.
      Resets.run(later(now, 660))
      refute_receive {:harness, :send, _, _}, 50

      :ok = Sessions.signal(high.id, "turn_ended", %{})
      Resets.run(later(now, 720))
      assert_receive {:harness, :send, id, _} when id == low.id
    end
  end

  describe "a new task that is to start after the reset" do
    test "waits in the queue while the allowance is used up, and then starts",
         %{coordinator: coordinator} do
      now = now()
      used_up(later(now, 3600))

      assert {:ok, result} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "Review the branch",
                 "name" => "review",
                 "after_reset" => true
               })

      assert result.decision == "queued"
      assert result.rule =~ "after_reset"
      assert result.task.wait_for == @harness
      until = result.task.wait_until
      assert DateTime.compare(until, later(now, 3600 + @margin)) in [:eq, :gt]
      refute_receive {:harness, :start, _, _}, 50

      {:ok, %{tasks: [listed]}} = Tools.call(coordinator, "list_tasks", %{})
      assert %{wait_for: @harness, wait_until: ^until} = listed

      Resets.run(later(now, 3600))
      refute_receive {:harness, :start, _, _}, 50

      Resets.run(later(until, 1))
      assert_receive {:harness, :start, id, "Review the branch"} when id == result.task.id
      assert session(result.task).wait_for == nil
    end

    test "starts at once when the allowance is not used up", %{coordinator: coordinator} do
      assert {:ok, result} =
               Tools.call(coordinator, "start_task", %{"brief" => "Go", "after_reset" => true})

      assert result.decision == "started"
      assert_receive {:harness, :start, _, "Go"}
      assert session(result.task).wait_for == nil
    end

    test "starts now when its wait is called off", %{coordinator: coordinator} do
      used_up(later(now(), 3600))

      {:ok, %{task: %{id: id}}} =
        Tools.call(coordinator, "start_task", %{"brief" => "Go", "after_reset" => true})

      refute_receive {:harness, :start, _, _}, 50

      {:ok, _} = Tools.call(coordinator, "cancel_task", %{"task_id" => id, "only_wait" => true})
      assert_receive {:harness, :start, ^id, "Go"}
      # The queue's process is let finish the start before the test ends.
      Joseph.Tasks.Dispatcher.dispatch()
      assert %Session{status: "running", wait_for: nil} = Sessions.get_session(id)
    end
  end
end
