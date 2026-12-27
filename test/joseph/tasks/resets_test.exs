defmodule Joseph.Tasks.ResetsTest do
  @moduledoc """
  A task stopped by a usage limit waits for the reset and is then told to
  carry on, and a new task can be made to wait for one.
  """

  use Joseph.DataCase

  import Ecto.Query
  import ExUnit.CaptureLog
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

  defp near?(%DateTime{} = at, %DateTime{} = expected),
    do: abs(DateTime.diff(at, expected)) <= 30

  # An error whose text says the limit resets at `at`.
  defp resets_at(at) do
    clock = at |> Calendar.strftime("%-I:%M%p") |> String.downcase()

    %{
      "error" => "rate_limit",
      "last_assistant_message" => "You've hit your limit · resets #{clock} (Etc/UTC)"
    }
  end

  # The carried-on tasks that the harness was given a message for, in order.
  defp carried_on do
    receive do
      {:harness, :send, id, text} -> if(text =~ @carry_on, do: [id], else: []) ++ carried_on()
    after
      50 -> []
    end
  end

  # A session that never answers a call, as one stuck in a long call would.
  defp unanswering(task) do
    Application.put_env(:joseph, Joseph.Sessions, call_timeout: 200)
    pid = GenServer.whereis(Sessions.Server.via(task.id))
    :sys.suspend(pid)

    on_exit(fn ->
      Application.delete_env(:joseph, Joseph.Sessions)
      if Process.alive?(pid), do: :sys.resume(pid)
    end)
  end

  defp limit_resume(settings) do
    old = Application.get_env(:joseph, :limit_resume)
    Application.put_env(:joseph, :limit_resume, settings)
    on_exit(fn -> Application.put_env(:joseph, :limit_resume, old) end)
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
      text = "You've hit your limit · resets 9pm (America/Chicago)"
      assert Resets.from_text(text, @at) == ~U[2026-12-14 03:00:00Z]

      assert Resets.from_text("resets Dec 13, 9pm (America/Chicago)", @at) ==
               ~U[2026-12-14 03:00:00Z]

      assert Resets.from_text("Limit reached. Resets at 9:30am (Europe/Lisbon).", @at) ==
               ~U[2026-12-14 09:30:00Z]
    end

    test "takes a time that has gone by today for tomorrow's" do
      assert Resets.from_text("resets 9pm (America/Chicago)", ~U[2026-12-14 04:00:00Z]) ==
               ~U[2026-12-15 03:00:00Z]
    end

    test "takes a time that went by a moment ago for the reset that has just happened" do
      assert Resets.from_text("resets 9pm (America/Chicago)", ~U[2026-12-14 03:00:20Z]) ==
               ~U[2026-12-14 03:00:00Z]

      assert Resets.from_text("resets 9pm (America/Chicago)", ~U[2026-12-14 03:04:59Z]) ==
               ~U[2026-12-14 03:00:00Z]

      assert Resets.from_text("resets 9pm (America/Chicago)", ~U[2026-12-14 03:05:01Z]) ==
               ~U[2026-12-15 03:00:00Z]
    end

    test "reads nothing from a time with no zone, an unknown zone or a far day" do
      codex = "You've hit your usage limit. Upgrade to Pro or try again at 9:15 PM."
      assert Resets.from_text(codex, @at) == nil
      assert Resets.from_text("resets 9pm (Mars/Olympus)", @at) == nil
      assert Resets.from_text("resets Jan 30, 9pm (America/Chicago)", @at) == nil
      assert Resets.from_text("resets Dec 12, 9pm (America/Chicago)", @at) == nil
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

      assert {:error, :not_waiting} =
               Sessions.limit_wait(task.id, {:resume, later(now, 600), later(now, 700)})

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

  describe "a task carried on that the limit stops again" do
    test "puts the others off to the reset its error names", %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      others = for name <- ~w(second third), do: waiting(coordinator, name, later(now, 600))

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]

      reset = %{later(now, 7200) | second: 0}
      :ok = Sessions.signal(first.id, "turn_failed", resets_at(reset))

      for task <- others do
        assert %Session{status: "idle", attention: nil, wait_for: @harness} = session(task)
        assert DateTime.compare(session(task).wait_until, later(reset, @margin)) == :eq
        assert actions(task, "limit_wait") == ["waiting", "moved"]
      end

      # Only the one that tried has used its try.
      Resets.run(later(now, 660))
      assert carried_on() == []
      assert [true] = for(%{"retried" => retried} <- reports(coordinator), do: retried)
    end

    test "puts the others off by a short pause when its error names no time",
         %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      other = waiting(coordinator, "other", later(now, 600))
      far = waiting(coordinator, "far", later(now, 86_400))

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]
      :ok = Sessions.signal(first.id, "turn_failed", @limit)

      assert near?(session(other).wait_until, later(now, 900))
      # One that already waits for a later time keeps it.
      assert DateTime.compare(session(far).wait_until, later(now, 86_400)) == :eq

      Resets.run(later(now, 660))
      assert carried_on() == []
      assert session(other).wait_for == @harness
    end

    test "leaves a task of another model's limit its time", %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5, model: "opus"})
      other = waiting(coordinator, "other", later(now, 900), %{model: "sonnet"})

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]
      error = resets_at(later(now, 7200))

      :ok =
        Sessions.signal(
          first.id,
          "turn_failed",
          Map.update!(error, "last_assistant_message", &("Opus limit. " <> &1))
        )

      assert DateTime.compare(session(other).wait_until, later(now, 900)) == :eq
    end

    test "puts off the tasks of every model when its error names none",
         %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5, model: "opus"})

      others =
        for model <- ~w(sonnet haiku),
            do: waiting(coordinator, model, later(now, 600), %{model: model})

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]
      reset = %{later(now, 7200) | second: 0}
      :ok = Sessions.signal(first.id, "turn_failed", resets_at(reset))

      for task <- others,
          do: assert(DateTime.compare(session(task).wait_until, later(reset, @margin)) == :eq)

      Resets.run(later(now, 660))
      assert carried_on() == []
    end

    test "does the same when it had waited in the queue", %{coordinator: coordinator} do
      now = now()
      used_up(later(now, 600))

      {:ok, %{task: %{id: id}}} =
        Tools.call(coordinator, "start_task", %{"brief" => "Go", "after_reset" => true})

      other = waiting(coordinator, "other", later(now, 780))

      Resets.run(later(now, 800))
      assert_receive {:harness, :start, ^id, "Go"}
      Joseph.Tasks.Dispatcher.dispatch()

      reset = %{later(now, 7200) | second: 0}
      :ok = Sessions.signal(id, "turn_failed", resets_at(reset))

      # It waits itself, for the first time, and the other is put off.
      assert %Session{wait_for: @harness} = Sessions.get_session(id)
      assert DateTime.compare(session(other).wait_until, later(reset, @margin)) == :eq
      Resets.run(later(now, 860))
      assert carried_on() == []
    end
  end

  describe "one task at a time" do
    test "a task that stops to ask a question is still in its turn", %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      second = waiting(coordinator, "second", later(now, 600))

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]
      {:ok, _} = Sessions.set_status(first.id, "waiting_input")
      {:ok, _} = Sessions.set_status(first.id, "running")

      Resets.run(later(now, 660))
      assert carried_on() == []
      assert session(second).wait_for == @harness
      assert Resets.busy?(@harness)

      :ok = Sessions.signal(first.id, "turn_ended", %{})
      refute Resets.busy?(@harness)
      Resets.run(later(now, 720))
      assert carried_on() == [second.id]
    end

    test "new tasks that are let go while there is no room for them count too",
         %{coordinator: coordinator} do
      # The test's clock runs ahead of the one a task is let go by.
      limit_resume(tick: nil, hold: :timer.hours(24))
      now = now()
      used_up(later(now, 3600))

      queued =
        for name <- ~w(one two three) do
          {:ok, task} =
            Tasks.start_task(coordinator, %{brief: "Do #{name}", name: name, after_reset: true})

          task
        end

      {:ok, policy} = Joseph.Policy.load()
      fill = for n <- 1..policy.max_concurrent, do: start(coordinator, "fill-#{n}")

      for seconds <- [7300, 7360, 7420], do: Resets.run(later(now, seconds))
      refute_receive {:harness, :start, _, _}, 50
      assert [nil, @harness, @harness] = Enum.map(queued, &session(&1).wait_for)

      for task <- fill, do: {:ok, _} = Tasks.cancel_task(coordinator, task.id)
      Joseph.Tasks.Dispatcher.dispatch()
      first = hd(queued).id
      assert_receive {:harness, :start, ^first, "Do one"}
      refute_receive {:harness, :start, _, _}, 50
    end

    test "a task whose word to carry on could not be typed yet counts too",
         %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      second = waiting(coordinator, "second", later(now, 600))

      Fake.hold_send(:typing)
      Resets.run(later(now, 600))
      Resets.run(later(now, 660))

      assert session(first).wait_for == nil
      assert session(second).wait_for == @harness
      assert Enum.uniq(carried_on()) == [first.id]
    end

    test "a task that hangs stops counting after a while", %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      second = waiting(coordinator, "second", later(now, 600))

      Resets.run(later(now, 600))
      assert carried_on() == [first.id]

      Resets.run(later(now, 3500))
      assert carried_on() == []

      # An hour after the first was let go, the second has its turn.
      Resets.run(later(now, 3720))
      assert carried_on() == [second.id]
      assert session(first).status == "running"
    end

    for attention <- ~w(stalled blocked) do
      test "a task that is #{attention} does not count", %{coordinator: coordinator} do
        now = now()
        first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
        second = waiting(coordinator, "second", later(now, 600))

        Resets.run(later(now, 600))
        assert carried_on() == [first.id]
        assert Resets.busy?(@harness)

        Repo.update_all(from(s in Session, where: s.id == ^first.id),
          set: [attention: unquote(attention)]
        )

        refute Resets.busy?(@harness)
        Resets.run(later(now, 660))
        assert carried_on() == [second.id]
      end
    end

    test "the older of two with the same priority goes first", %{coordinator: coordinator} do
      now = now()
      younger = waiting(coordinator, "younger", later(now, 600))
      older = waiting(coordinator, "older", later(now, 600))

      Repo.update_all(from(s in Session, where: s.id == ^older.id),
        set: [created_at: DateTime.add(younger.created_at, -3600, :second)]
      )

      Resets.run(later(now, 600))
      assert carried_on() == [older.id]
    end

    test "a pass ends only the wait it saw", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "seen", later(now, 600))
      seen = session(task).wait_until

      # Somebody tries the task, it stops on the limit again and waits anew.
      {:ok, _} = Sessions.send_input(task.id, %{body: "Try again", sender: "user"})
      assert_receive {:harness, :send, _, "Try again"}
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      {:ok, _} = Sessions.limit_wait(task.id, {:until, later(now, 36_000), "error"})

      assert {:error, :wait_moved} = Sessions.limit_wait(task.id, {:resume, seen, now})
      assert carried_on() == []
      assert session(task).wait_for == @harness
    end

    test "a pass moves only the wait it saw", %{coordinator: coordinator} do
      now = now()
      task = start(coordinator, "unknown")
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      assert session(task).wait_until == nil

      # While the pass reads the figures, the wait gets a time of its own.
      {:ok, _} = Sessions.limit_wait(task.id, {:until, later(now, 7200), "error"})

      assert {:error, :wait_moved} =
               Sessions.limit_wait(task.id, {:until, later(now, 900), "assumed", nil})

      assert DateTime.compare(session(task).wait_until, later(now, 7200)) == :eq
    end

    test "moves that are each under an hour are reported once they add up",
         %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "creep", later(now, 600))

      for n <- 1..3,
          do:
            {:ok, _} = Sessions.limit_wait(task.id, {:until, later(now, 600 + n * 3000), "usage"})

      # 50 minutes says nothing, 100 does, and the next 50 again nothing.
      assert [_first, %{"moved" => true, "resumes_at" => resumes_at}] = reports(coordinator)
      {:ok, resumes_at, 0} = DateTime.from_iso8601(resumes_at)
      assert DateTime.compare(resumes_at, later(now, 6600)) == :eq
    end

    test "a session that answers late is not let go beside the next one",
         %{coordinator: coordinator} do
      now = now()
      late = waiting(coordinator, "late", later(now, 600), %{priority: 5})
      next = waiting(coordinator, "next", later(now, 600))
      seen = session(late).wait_until

      # The pass gave up on the first and let the second go.
      {:ok, _} =
        Sessions.limit_wait(next.id, {:resume, session(next).wait_until, later(now, 600)})

      assert carried_on() == [next.id]

      assert {:error, :busy} = Sessions.limit_wait(late.id, {:resume, seen, later(now, 600)})
      assert carried_on() == []
      assert %Session{wait_for: @harness, wait_released_at: nil} = session(late)
    end

    test "a task whose word to carry on is cancelled holds the others no longer",
         %{coordinator: coordinator} do
      now = now()
      first = waiting(coordinator, "first", later(now, 600), %{priority: 5})
      second = waiting(coordinator, "second", later(now, 600))

      Fake.hold_send(:typing)
      Resets.run(later(now, 600))
      assert Resets.busy?(@harness)
      # The harness was asked to type it, and could not.
      assert carried_on() == [first.id]

      [input] =
        for %{sender: "server", state: "queued"} = input <- Sessions.list_inputs(first.id),
            do: input

      {:ok, _} = Sessions.cancel_input(first.id, input.seq, %{sender: "user"})
      assert %Session{status: "idle", wait_released_at: nil} = session(first)
      refute Resets.busy?(@harness)

      Fake.hold_send(nil)
      Resets.run(later(now, 660))
      assert carried_on() == [second.id]
    end
  end

  describe "a pass" do
    setup do
      old = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(old, "codex", Fake))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, old) end)
    end

    test "goes on past a session that does not answer", %{coordinator: coordinator} do
      now = now()
      stuck = waiting(coordinator, "stuck", later(now, 600), %{priority: 5})
      same = waiting(coordinator, "same", later(now, 600))
      other = start(coordinator, "other", %{harness: "codex"})
      :ok = Sessions.signal(other.id, "turn_failed", @limit)
      {:ok, _} = Sessions.limit_wait(other.id, {:until, later(now, 600), "usage"})

      unanswering(stuck)
      log = capture_log(fn -> Resets.run(later(now, 600)) end)

      assert log =~ "task #{stuck.id} did not answer"
      assert Enum.sort(carried_on()) == Enum.sort([same.id, other.id])
      assert session(stuck).wait_for == @harness
    end

    test "loses nothing when ending a wait fails half way", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "half", later(now, 600))

      # The message to carry on cannot be written: its number is taken.
      pid = GenServer.whereis(Sessions.Server.via(task.id))
      :sys.replace_state(pid, &%{&1 | next_input_seq: 1})
      ref = Process.monitor(pid)

      capture_log(fn ->
        Resets.run(later(now, 600))
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      end)

      assert carried_on() == []
      assert %Session{status: "idle", wait_for: @harness} = session(task)
      assert actions(task, "limit_resumed") == []

      # The next pass finds it waiting still.
      Resets.run(later(now, 660))
      assert carried_on() == [task.id]
    end

    test "reads the usage figures again before it lets a task go", %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "fresh", later(now, 600))
      test = self()

      # Stands in for the collector: asked for new figures, it finds the
      # allowance used up after all.
      spawn_link(fn ->
        Process.register(self(), Joseph.Usage.Collector)
        send(test, :ready)

        receive do
          {:"$gen_call", from, {:refresh, [@harness], true}} ->
            used_up(later(now, 3600))
            GenServer.reply(from, :ok)
        end
      end)

      assert_receive :ready
      Resets.run(later(now, 600))

      assert carried_on() == []
      assert DateTime.compare(session(task).wait_until, later(now, 3600 + @margin)) == :eq
    end
  end

  describe "the process" do
    test "is one of the application's children unless it is switched off" do
      limit_resume([])
      assert Joseph.Tasks.Resets in Joseph.Application.timed()

      Application.put_env(:joseph, :limit_resume, tick: nil)
      refute Joseph.Tasks.Resets in Joseph.Application.timed()
    end

    test "makes its passes by itself", %{coordinator: coordinator} do
      task = waiting(coordinator, "ticked", later(now(), -10))

      limit_resume(tick: 20)
      start_supervised!(Resets)

      assert_receive {:harness, :send, id, text} when id == task.id, 2000
      assert text =~ @carry_on
      assert session(task).wait_for == nil
    end

    test "works out a task's time as soon as its turn has failed", %{coordinator: coordinator} do
      # No pass by the clock comes in the test's time.
      limit_resume(tick: :timer.hours(1))
      start_supervised!(Resets)

      task = start(coordinator, "kicked")
      :ok = Sessions.signal(task.id, "turn_failed", @limit)

      # The pass is made by another process, so the test waits for its report.
      assert Enum.any?(1..100, fn _try ->
               reports(coordinator) != [] or Process.sleep(20) != :ok
             end)

      assert [%{"basis" => "assumed", "waits_for" => @harness}] = reports(coordinator)
      assert session(task).wait_until != nil
    end
  end

  describe "Joseph and the user" do
    test "hear again when the time moves far", %{coordinator: coordinator} do
      task = start(coordinator, "moved-far")
      now = now()
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      Resets.run(now)
      assert [%{"basis" => "assumed"}] = reports(coordinator)

      used_up(later(now, 5 * 86_400))
      Resets.run(later(now, 900))

      until = DateTime.to_iso8601(session(task).wait_until)
      assert DateTime.compare(session(task).wait_until, later(now, 5 * 86_400 + @margin)) == :eq

      assert [_first, %{"moved" => true, "resumes_at" => ^until, "basis" => "usage"} = moved] =
               reports(coordinator)

      assert moved["waits_for"] == @harness
    end

    test "hear of a wait called off before its time was known", %{coordinator: coordinator} do
      task = start(coordinator, "early")
      :ok = Sessions.signal(task.id, "turn_failed", @limit)
      assert reports(coordinator) == []

      {:ok, _} =
        Tools.call(coordinator, "cancel_task", %{"task_id" => task.id, "only_wait" => true})

      assert %Session{status: "idle", attention: "turn_failed", wait_for: nil} = session(task)

      assert [
               %{"wait_cancelled" => true, "error" => "usage_limit_exceeded", "times" => 1} =
                 report
             ] =
               reports(coordinator)

      refute Map.has_key?(report, "waits_for")

      # One called off after its time was known was reported then.
      known = waiting(coordinator, "known", later(now(), 600))
      {:ok, _} = Sessions.limit_wait(known.id, {:cancel, %{sender: "user"}})
      Resets.run(now())
      assert [_early, %{"waits_for" => @harness}] = reports(coordinator)
    end

    test "keep a message that still waits for their choice", %{coordinator: coordinator} do
      task = waiting(coordinator, "unconfirmed", later(now(), 600))
      pid = GenServer.whereis(Sessions.Server.via(task.id))

      Repo.update_all(from(s in Session, where: s.id == ^task.id),
        set: [attention: "message_unconfirmed"]
      )

      :sys.replace_state(pid, &put_in(&1.session.attention, "message_unconfirmed"))

      {:ok, _} = Sessions.limit_wait(task.id, {:cancel, %{sender: "user"}})
      assert %Session{attention: "message_unconfirmed", wait_for: nil} = session(task)
    end

    test "have their message go to a task before the word to carry on",
         %{coordinator: coordinator} do
      now = now()
      task = waiting(coordinator, "held", later(now, 600))
      id = task.id

      Fake.hold_send(:typing)
      Resets.run(later(now, 600))
      assert_receive {:harness, :send, ^id, text}
      assert text =~ @carry_on

      {:ok, _} = Sessions.send_input(id, %{body: "Stop there.", sender: "user"})
      Fake.hold_send(nil)
      send(GenServer.whereis(Sessions.Server.via(id)), :check_agent)

      assert_receive {:harness, _operation, ^id, "Stop there."}
      :ok = Sessions.signal(id, "turn_ended", %{})
      assert carried_on() == []

      assert ["cancelled"] =
               for(%{sender: "server"} = input <- Sessions.list_inputs(id), do: input.state)
    end

    test "are refused a switch that is not true or false", %{coordinator: coordinator} do
      task = waiting(coordinator, "switch", later(now(), 600))

      assert {:error, message} =
               Tools.call(coordinator, "cancel_task", %{
                 "task_id" => task.id,
                 "only_wait" => "true"
               })

      assert message =~ "only_wait must be true or false"
      assert message =~ "Nothing was cancelled"
      assert %Session{status: "idle", wait_for: @harness} = session(task)

      used_up(later(now(), 3600))

      assert {:error, message} =
               Tools.call(coordinator, "start_task", %{"brief" => "Go", "after_reset" => "true"})

      assert message =~ "after_reset must be true or false"
      assert message =~ "Nothing was started"
      refute_receive {:harness, :start, _, _}, 50
      assert [_only] = Repo.all(from s in Session, where: s.kind != "coordinator")
    end
  end

  describe "a new task that is to start after the reset, further" do
    test "does not wait for the limit of another model", %{coordinator: coordinator} do
      now = now()
      opus = waiting(coordinator, "opus", later(now, 5 * 86_400), %{model: "opus"})
      until = session(opus).wait_until

      assert Resets.start_after(@harness, "sonnet", now) == :now
      assert Resets.start_after(@harness, "claude-opus-5-5", now) == {:ok, until}
      assert Resets.start_after(@harness, nil, now) == {:ok, until}
    end

    test "is told when its brief joined an open task and went at once",
         %{coordinator: coordinator} do
      now = now()
      used_up(later(now, 86_400))
      workspace = %{"type" => "named", "name" => "shared-notes"}

      open =
        waiting(coordinator, "open", later(now, 86_400), %{
          workspace: %{type: "named", name: "shared-notes"}
        })

      assert {:ok, result} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "Review it after the reset",
                 "after_reset" => true,
                 "workspace" => workspace
               })

      assert result.decision == "joined"
      assert result.task.id == open.id
      assert result.after_reset_ignored =~ "sent to it at once"

      # A brief that joins without asking to wait is told nothing of it.
      assert {:ok, plain} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "More",
                 "workspace" => workspace
               })

      refute Map.has_key?(plain, :after_reset_ignored)
    end

    test "holds no workspace while it waits", %{coordinator: coordinator} do
      now = now()
      used_up(later(now, 5 * 86_400))
      workspace = %{type: "named", name: "shared-notes"}

      {:ok, waits} =
        Tasks.start_task(coordinator, %{
          brief: "Later",
          name: "later",
          after_reset: true,
          workspace: workspace
        })

      waits = session(waits)
      assert %Session{status: "queued", wait_for: @harness} = waits

      {:ok, next} =
        Sessions.create_session(%{
          kind: "worker",
          name: "next",
          harness: @harness,
          status: "queued",
          workspace_id: waits.workspace_id,
          parent_id: coordinator.id,
          config_version: waits.config_version
        })

      {:ok, _} = Sessions.send_input(next.id, %{body: "Now", sender: "session/#{coordinator.id}"})
      Joseph.Tasks.Dispatcher.dispatch()

      next_id = next.id
      assert_receive {:harness, :start, ^next_id, "Now"}
      assert session(waits).status == "queued"
    end
  end
end
