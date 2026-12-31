defmodule Joseph.SandboxStartTest do
  # What the sandbox setting does to the start of a task: nothing until it
  # is turned on, a refusal in plain words when a task that must be
  # sandboxed cannot be, and the setting that decided kept for the card.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.{Sandbox, Sessions, Tasks, Workspaces}
  alias Joseph.Workspaces.Workspace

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
        # A server with a sandbox reads its own policy file and never the
        # starter, so it has one here, with nothing in it.
        if set_up? do
          set_up()
          write_policy("sandbox:\n  default: off")
        end

        task = start(joseph)
        id = task.id
        assert_receive {:harness, :start, ^id, _brief}
        refute_received {:harness, :sandboxed, ^id, _}
        refute settled(task).sandbox
        assert [%{"sandbox" => false}] = events(task, "harness_started")

        # The setting that decided is kept where a sandbox is set up.
        assert settled(task).sandbox_rule == if(set_up?, do: "sandbox.default=off")
      end
    end
  end

  describe "a mistake in the sandbox section" do
    @mistake "sandbox:\n  workspace:\n    scratch: on\n"

    test "stops no task on a server with no sandbox, and Joseph and the log are told", %{
      joseph: joseph
    } do
      write_policy(@mistake <> "delegation:\n  max_concurrent: 3\n")

      log =
        capture_log(fn ->
          assert {:ok, %{task: task, sandbox_ignored: told}} =
                   Tasks.delegate(joseph, %{brief: "the brief"})

          id = task.id
          assert_receive {:harness, :start, ^id, _brief}
          refute settled(task).sandbox
          assert told =~ "workspace"
          assert told =~ "runs outside one"
          send(self(), {:told, told})
        end)

      assert_received {:told, told}
      assert log =~ told

      # The rest of the file counts as it did.
      assert {:ok, %Joseph.Policy{max_concurrent: 3}} = Joseph.Policy.load()

      # The tool passes it on.
      assert {:ok, %{sandbox_ignored: ^told}} =
               Joseph.MCP.Tools.call(joseph, "start_task", %{"brief" => "another"})

      # Without the mistake nothing is said.
      write_policy("sandbox:\n  default: off\n")
      assert {:ok, result} = Tasks.delegate(joseph, %{brief: "a third"})
      refute Map.has_key?(result, :sandbox_ignored)
    end

    test "is a key that is there twice too, or a repository that is not listed", %{
      joseph: joseph
    } do
      for {yaml, named} <- [
            {"sandbox:\n  default: on\n  default: off", ~s("default" is there twice)},
            {"sandbox:\n  default: on\nsandbox:\n  default: on", ~s("sandbox" is there twice)},
            {"sandbox:\n  default: on\n  repos:\n    ap: on", ~s(sandbox.repos names "ap")},
            {"sandbox:\n  no_push: [ap]", ~s(sandbox.no_push names "ap")}
          ] do
        write_policy(yaml <> "\ndelegation:\n  max_concurrent: 3\n  max_concurrent: 3")
        log = capture_log(fn -> send(self(), Tasks.delegate(joseph, %{brief: "the brief"})) end)
        assert_received {:ok, %{task: task, sandbox_ignored: told}}
        refute settled(task).sandbox
        assert told =~ named
        assert log =~ told
        assert {:ok, %Joseph.Policy{max_concurrent: 3}} = Joseph.Policy.load()
      end

      # A key that is twice elsewhere takes nothing from a plain `on`.
      write_policy("sandbox:\n  default: on\ndelegation:\n  reuse: new\n  reuse: new")
      assert {:error, {:sandbox, :not_set_up}} = Tasks.delegate(joseph, %{brief: "b"})

      for text <- ["", "# Guidance\n", "---\n\n---\n", "---\n# sandbox:\n---\n"] do
        File.write!(Joseph.Policy.path(), text)
        assert {:ok, %Joseph.Policy{sandbox_problem: nil}} = Joseph.Policy.load()
      end
    end

    test "still stops every task on a server with one", %{joseph: joseph} do
      set_up()
      Fake.sandbox(true)
      write_policy(@mistake)

      assert {:error, {:invalid_policy, [_ | _]}} = Tasks.start_task(joseph, %{brief: "b"})
      assert {:error, {:policy_unreadable, [_ | _]}} = Sandbox.wanted("scratch", nil)
    end
  end

  describe "on a server with a sandbox, a policy that is lost" do
    setup do
      set_up()
      Fake.sandbox(true)
      :ok
    end

    defp refused(joseph) do
      before = {length(Sessions.list_sessions()), Joseph.Repo.aggregate(Workspace, :count)}

      assert {:error, {:sandbox, {:policy_unreadable, [_ | _]} = reason}} =
               Tasks.start_task(joseph, %{brief: "b"})

      assert before ==
               {length(Sessions.list_sessions()), Joseph.Repo.aggregate(Workspace, :count)}

      assert Workspaces.explain({:sandbox, reason}) =~ "Nothing was started."
    end

    test "starts nothing where the file is missing, in place of the starter", %{joseph: joseph} do
      refute File.exists?(Joseph.Policy.path())
      refused(joseph)
    end

    test "starts nothing where its front matter never closes", %{joseph: joseph} do
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
      whole = File.read!(Joseph.Policy.path())
      assert {:ok, :on, _rule} = Sandbox.wanted("scratch", nil)

      # The same file cut short reads as a body with no settings at all.
      [cut, _rest] = String.split(whole, "\n---\n", parts: 2)
      File.write!(Joseph.Policy.path(), cut <> "\n\n# Guidance\n")
      assert {:ok, %Joseph.Policy{}} = Joseph.Policy.load()
      refused(joseph)
    end

    test "starts nothing where it is empty, or holds nothing but its first line", %{
      joseph: joseph
    } do
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
      whole = File.read!(Joseph.Policy.path())
      assert {:ok, :on, _rule} = Sandbox.wanted("scratch", nil)

      # What is left when the disk fills up, or when an editor empties the
      # file before it writes, and front matter that says nothing.
      for text <- [
            "",
            "\n",
            "---",
            "---\n",
            "---\n\n---\n",
            "---\n# sandbox:\n---\n",
            "# Guidance\n"
          ] do
        File.write!(Joseph.Policy.path(), text)
        assert {:ok, %Joseph.Policy{}} = Joseph.Policy.load()
        refused(joseph)
      end

      # A file cut anywhere before the end of its front matter.
      {closed, _} = :binary.match(whole, "\n---\n\n#")

      for length <- 0..(closed + 3) do
        File.write!(Joseph.Policy.path(), binary_part(whole, 0, length))
        assert {:error, {:policy_unreadable, _}} = Sandbox.wanted("scratch", nil)
      end
    end

    test "leaves a task that is in the sandbox in it", %{joseph: joseph} do
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
      task = start(joseph)
      File.rm!(Joseph.Policy.path())
      assert {:ok, :on, _} = Sandbox.decide(settled(task))
    end
  end

  describe "turned on for a kind of task" do
    setup do
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
    end

    test "a task that cannot be sandboxed is not made, and Joseph is told why", %{joseph: joseph} do
      # No sandbox is set up on the server.
      before = {length(Sessions.list_sessions()), Joseph.Repo.aggregate(Workspace, :count)}
      assert {:error, {:sandbox, :not_set_up} = reason} = Tasks.start_task(joseph, %{brief: "b"})

      assert before ==
               {length(Sessions.list_sessions()), Joseph.Repo.aggregate(Workspace, :count)}

      assert Workspaces.explain(reason) == Sandbox.explain(:not_set_up)
      assert Workspaces.explain(reason) =~ "Nothing was started."
    end

    test "a harness that cannot run in the sandbox is not started bare", %{joseph: joseph} do
      set_up()

      assert {:error, {:sandbox, {:harness, harness}} = reason} =
               Tasks.start_task(joseph, %{brief: "b"})

      assert Workspaces.explain(reason) == Sandbox.explain({:harness, harness})
    end

    test "a task whose sandbox cannot be made does not start, and says why", %{joseph: joseph} do
      # The sandbox's program is there and makes nothing.
      set_up(command: System.find_executable("false"))
      Fake.sandbox(true)
      task = start(joseph)
      id = task.id
      refute_receive {:harness, :start, ^id, _}, 200
      session = settled(task)
      assert session.status == "failed"
      # It is marked when it is made, so nothing later runs it bare.
      assert session.sandbox
      assert [%{"reason" => reason}] = events(task, "harness_error")
      assert reason == Sandbox.explain(:unusable)
      assert reason =~ "Nothing was started."
      assert events(task, "harness_started") == []

      # Joseph is told in the same words.
      assert Enum.any?(Sessions.list_events(joseph.id), fn event ->
               event.payload |> Jason.encode!() |> String.contains?("Nothing was started.")
             end) or
               Enum.any?(Sessions.list_inputs(joseph.id), &(&1.content =~ "Nothing was started."))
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
      assert settled(task).sandbox_rule == "sandbox.workspaces.scratch=on"
      assert [%{"sandbox" => true}] = events(task, "harness_started")

      # Its instructions say so, and what to do about what is missing.
      assert Joseph.Harness.context(settled(task)).instructions =~ "You run in a sandbox"

      # Turning the policy off later does not let it out.
      write_policy("sandbox:\n  default: off\n")
      assert {:ok, :on, _} = Sandbox.decide(settled(task))
    end
  end
end
