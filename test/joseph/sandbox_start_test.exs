defmodule Joseph.SandboxStartTest do
  # What the sandbox setting does to the start of a task: nothing until it
  # is turned on, a refusal in plain words when a task that must be
  # sandboxed cannot be, and a note in the log when it only records.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.{Sandbox, Sessions, Tasks}

  @usable usable?()

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    on_exit(fn -> Application.delete_env(:joseph, Fake) end)
    %{joseph: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp start(joseph, attrs \\ %{}) do
    {:ok, task} = Tasks.start_task(joseph, Map.merge(%{brief: "the brief"}, attrs))
    task
  end

  defp events(task, type),
    do: for(event <- Sessions.list_events(task.id), event.type == type, do: event.payload)

  defp settled(task) do
    with pid when is_pid(pid) <- GenServer.whereis(Sessions.Server.via(task.id)),
         do: :sys.get_state(pid)

    Sessions.get_session(task.id)
  catch
    :exit, _ -> Sessions.get_session(task.id)
  end

  describe "with nothing turned on" do
    test "a task starts as it always has, sandbox set up or not", %{joseph: joseph} do
      for set_up? <- [false, true] do
        if set_up?, do: set_up()
        task = start(joseph)
        id = task.id
        assert_receive {:harness, :start, ^id, _brief}
        refute_received {:harness, :sandboxed, ^id, _}
        refute settled(task).sandbox
        assert [%{"sandbox" => false}] = events(task, "harness_started")
        assert events(task, "sandbox_recorded") == []
      end
    end
  end

  describe "turned on for a kind of task" do
    setup do
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
    end

    test "a task that cannot be sandboxed does not start, and says why", %{joseph: joseph} do
      # No sandbox is set up on the server.
      task = start(joseph)
      id = task.id
      refute_receive {:harness, :start, ^id, _}, 200
      session = settled(task)
      assert session.status == "failed"
      # It is marked before anything is tried, so nothing later runs it bare.
      assert session.sandbox
      assert [%{"reason" => reason}] = events(task, "harness_error")
      assert reason == Sandbox.explain(:not_set_up)
      assert reason =~ "Nothing was started."
      assert events(task, "harness_started") == []

      # Joseph is told in the same words.
      assert Enum.any?(Sessions.list_events(joseph.id), fn event ->
               event.payload |> Jason.encode!() |> String.contains?("Nothing was started.")
             end) or
               Enum.any?(Sessions.list_inputs(joseph.id), &(&1.content =~ "Nothing was started."))
    end

    test "a harness that cannot run in the sandbox is not started bare", %{joseph: joseph} do
      set_up()
      task = start(joseph)
      id = task.id
      refute_receive {:harness, :start, ^id, _}, 200
      assert settled(task).status == "failed"
      assert [%{"reason" => reason}] = events(task, "harness_error")
      assert reason == Sandbox.explain({:harness, task.harness})
    end

    test "a task of another kind is not touched", %{joseph: joseph} do
      task = start(joseph, %{workspace: %{type: "none"}})
      id = task.id
      assert_receive {:harness, :start, ^id, _brief}
      refute settled(task).sandbox
    end

    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "a task that can be sandboxed starts in one, and stays in it", %{joseph: joseph} do
      set_up()
      Fake.sandbox(true)
      task = start(joseph)
      id = task.id
      assert_receive {:harness, :sandboxed, ^id, %Sandbox{} = sandbox}
      assert_receive {:harness, :start, ^id, _brief}
      assert sandbox.home == Sandbox.home(id)
      assert settled(task).sandbox
      assert [%{"sandbox" => true}] = events(task, "harness_started")

      # Its instructions say so, and what to do about what is missing.
      assert Joseph.Harness.context(settled(task)).instructions =~ "You run in a sandbox"

      # Turning the policy off later does not let it out.
      write_policy("sandbox:\n  default: off\n")
      assert {:ok, :on, _} = Sandbox.decide(settled(task))
    end
  end

  describe "set to record" do
    setup do
      write_policy("sandbox:\n  default: record\n")
    end

    test "the task runs as before, and its log says why a sandbox would have refused it",
         %{joseph: joseph} do
      task = start(joseph)
      id = task.id
      assert_receive {:harness, :start, ^id, _brief}
      refute_received {:harness, :sandboxed, ^id, _}
      refute settled(task).sandbox

      assert [%{"would" => "not_start", "reason" => reason, "rule" => "sandbox.default=record"}] =
               events(task, "sandbox_recorded")

      assert reason =~ "no sandbox is set up"
    end

    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "the log says when it could have run in one", %{joseph: joseph} do
      set_up()
      Fake.sandbox(true)
      task = start(joseph)
      id = task.id
      assert_receive {:harness, :start, ^id, _brief}
      refute_received {:harness, :sandboxed, ^id, _}
      assert [%{"would" => "start"}] = events(task, "sandbox_recorded")
    end
  end
end
