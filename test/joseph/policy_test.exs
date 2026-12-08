defmodule Joseph.PolicyTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks

  setup do
    source =
      Path.join(System.tmp_dir!(), "joseph-test/policy-#{System.unique_integer([:positive])}")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])

    git!(source, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "--quiet",
      "--allow-empty",
      "-m",
      "first"
    ])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(source)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Joseph.Paths.get(:config))
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp write_policy(yaml) do
    File.mkdir_p!(Joseph.Paths.get(:config))
    File.write!(Policy.path(), "---\n#{yaml}\n---\n\n# Guidance\n\nDelegate.\n")
  end

  defp delegate(coordinator, attrs) do
    {:ok, result} = Tasks.delegate(coordinator, Map.put_new(attrs, :brief, "the brief"))
    result
  end

  defp on_branch(branch), do: %{workspace: %{type: "repo", repo: "app", branch: branch}}

  defp decisions(session) do
    for %{type: "policy_decision", payload: payload} <- Sessions.list_events(session.id),
        do: {payload["decision"], payload["rule"]}
  end

  defp status(session), do: Sessions.get_session(session.id).status

  describe "parse/1" do
    test "reads the front matter and the body" do
      text = """
      ---
      delegation:
        default_harness: codex
        reuse: new
        when_busy: ask
        max_concurrent: 2
      workspaces:
        default: scratch
        scratch_ttl: 12h
      interrupts:
        always: [task_failed]
      ---

      # How to coordinate

      Delegate.
      """

      assert {:ok, policy} = Policy.parse(text)

      assert %Policy{
               default_harness: "codex",
               reuse: "new",
               when_busy: "ask",
               max_concurrent: 2,
               scratch_ttl: 43_200,
               body: "# How to coordinate\n\nDelegate."
             } = policy

      assert policy.version =~ ~r/\A[0-9a-f]{12}\z/
    end

    test "uses the defaults for what is left out, and for a file with no front matter" do
      assert {:ok, %Policy{reuse: "per-workspace", when_busy: "queue", max_concurrent: 4}} =
               Policy.parse("---\ndelegation:\n  default_harness: claude-code\n---\n")

      assert {:ok, %Policy{max_concurrent: 4, body: "Just guidance."}} =
               Policy.parse("Just guidance.\n")
    end

    test "names every setting that is wrong" do
      text =
        "---\ndelegation:\n  reuse: sometimes\n  max_concurrent: lots\nworkspaces:\n  scratch_ttl: soon\n---\n"

      assert {:error, {:invalid_policy, [reuse, max, ttl]}} = Policy.parse(text)
      assert reuse =~ "delegation.reuse must be one of new, per-workspace, per-topic"
      assert max =~ "delegation.max_concurrent"
      assert ttl =~ "workspaces.scratch_ttl"

      assert {:error, {:invalid_policy, [_]}} = Policy.parse("---\n: : :\n  - [\n---\n")
    end

    test "the starter template is a valid policy" do
      assert {:ok, %Policy{max_concurrent: 4, body: "# How to coordinate" <> _}} = Policy.load()
    end
  end

  describe "a new task" do
    test "starts, records its decision and the policy version", %{coordinator: coordinator} do
      {:ok, policy} = Policy.load()

      assert %{task: task, decision: "started", rule: "workspace is free"} =
               delegate(coordinator, %{})

      assert %Session{status: "running", harness: "claude-code"} = task
      assert task.config_version == policy.version
      assert decisions(task) == [{"started", "workspace is free"}]
    end

    test "takes its harness and scratch ttl from the policy", %{coordinator: coordinator} do
      write_policy("delegation:\n  default_harness: codex\nworkspaces:\n  scratch_ttl: 2h")
      assert {:error, {:unknown_harness, "codex"}} = Tasks.delegate(coordinator, %{brief: "a"})

      %{task: task} = delegate(coordinator, %{harness: "claude-code"})
      assert Joseph.Workspaces.get(task.workspace_id).ttl == 7_200
    end

    test "is refused while the policy file is not valid", %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: panic")

      assert {:error, {:invalid_policy, [problem]}} = Tasks.delegate(coordinator, %{brief: "a"})
      assert problem =~ "delegation.when_busy"
      assert Tasks.list_tasks() == []
    end
  end

  describe "max_concurrent" do
    test "holds a task back until another has finished its turn", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 2")

      %{task: first} = delegate(coordinator, %{name: "one"})
      %{task: _second} = delegate(coordinator, %{name: "two"})

      assert %{task: third, decision: "queued", rule: "delegation.max_concurrent=2"} =
               delegate(coordinator, %{name: "three"})

      assert third.status == "queued"
      assert [%Input{state: "queued"}] = Sessions.list_inputs(third.id)
      assert decisions(third) == [{"queued", "delegation.max_concurrent=2"}]

      :ok = Sessions.signal(first.id, "turn_ended")
      :ok = Tasks.Dispatcher.dispatch()

      assert status(third) == "running"
      assert [%Input{state: "delivered"}] = Sessions.list_inputs(third.id)
    end

    test "starts waiting tasks by priority, then age", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 1")

      %{task: first} = delegate(coordinator, %{})
      %{task: low} = delegate(coordinator, %{})
      %{task: high} = delegate(coordinator, %{priority: 5})

      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})
      :ok = Tasks.Dispatcher.dispatch()

      assert status(high) == "running"
      assert status(low) == "queued"
    end

    test "0 means no limit", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 0")

      for _ <- 1..6 do
        assert %{decision: "started"} = delegate(coordinator, %{})
      end
    end
  end

  describe "reuse and when_busy" do
    test "per-workspace sends the request to the session in that workspace",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, on_branch("one"))
      :ok = Sessions.signal(first.id, "turn_ended")

      assert %{task: joined, decision: "joined", rule: "delegation.reuse=per-workspace"} =
               delegate(coordinator, Map.put(on_branch("one"), :brief, "and this"))

      assert joined.id == first.id
      assert [_, %Input{body: "and this", state: "delivered"}] = Sessions.list_inputs(first.id)
      assert {"joined", "delegation.reuse=per-workspace"} in decisions(first)
      assert length(Tasks.list_tasks()) == 1
    end

    test "when_busy: queue puts the request behind the current turn",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: joined, decision: "joined", rule: "delegation.when_busy=queue"} =
               delegate(coordinator, Map.put(on_branch("one"), :brief, "and this"))

      assert joined.id == first.id
      assert [_, %Input{body: "and this", state: "queued"}] = Sessions.list_inputs(first.id)
    end

    test "when_busy: new-session makes a session that waits for the workspace",
         %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: new-session")
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: second, decision: "queued", rule: "delegation.when_busy=new-session"} =
               delegate(coordinator, on_branch("one"))

      assert second.id != first.id
      assert second.workspace_id == first.workspace_id
      assert second.status == "queued"

      # An idle session still holds the worktree.
      :ok = Sessions.signal(first.id, "turn_ended")
      :ok = Tasks.Dispatcher.dispatch()
      assert status(second) == "queued"

      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})
      :ok = Tasks.Dispatcher.dispatch()
      assert status(second) == "running"
    end

    test "when_busy: ask does nothing and says so", %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: ask")
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: busy, decision: "ask", rule: "delegation.when_busy=ask"} =
               delegate(coordinator, on_branch("one"))

      assert busy.id == first.id
      assert [%Input{}] = Sessions.list_inputs(first.id)
      assert length(Tasks.list_tasks()) == 1
      assert decisions(coordinator) == [{"ask", "delegation.when_busy=ask"}]

      assert {:error, {:ask_user, id}} =
               Tasks.start_task(coordinator, Map.put(on_branch("one"), :brief, "b"))

      assert id == first.id
    end

    test "reuse: new never joins, and a second session waits for the worktree",
         %{coordinator: coordinator} do
      write_policy("delegation:\n  reuse: new")
      %{task: first} = delegate(coordinator, on_branch("one"))
      :ok = Sessions.signal(first.id, "turn_ended")

      assert %{task: second, decision: "queued", rule: "delegation.reuse=new"} =
               delegate(coordinator, on_branch("one"))

      assert second.id != first.id

      assert %{decision: "started"} = delegate(coordinator, on_branch("two"))
    end

    test "scratch tasks never share", %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, %{})
      %{task: second, decision: "started"} = delegate(coordinator, %{})

      assert first.workspace_id != second.workspace_id
    end
  end
end
