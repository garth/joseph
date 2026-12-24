defmodule Joseph.ScheduleLanesTest do
  # A schedule that names the lane its tasks take, against each git mode.
  # Works on real git repositories in the temporary directory, as the test
  # of the modes does: a bare one as the remote, and the listed checkout.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Policy
  alias Joseph.Schedules
  alias Joseph.Schedules.{Schedule, Scheduler}
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    base = Path.join(System.tmp_dir!(), "joseph-test/lanes-#{System.unique_integer([:positive])}")
    remote = Path.join(base, "remote.git")
    source = Path.join(base, "source")

    File.mkdir_p!(base)
    git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(base, ["clone", "--quiet", remote, source])
    git!(source, ["config", "user.name", "Test"])
    git!(source, ["config", "user.email", "test@example.com"])
    git!(source, ["checkout", "--quiet", "-b", "main"])
    File.write!(Path.join(source, "log.txt"), "one\n")
    git!(source, ["add", "log.txt"])
    git!(source, ["commit", "--quiet", "-m", "first"])
    git!(source, ["push", "--quiet", "-u", "origin", "main"])
    git!(source, ["remote", "set-head", "origin", "main"])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
      File.rm_rf!(Paths.get(:config))
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  # Lists the repository with `mode`, or as a bare path, which is mixed.
  defp repos(mode) do
    source = Workspaces.repo_path("app")
    entry = if mode, do: %{path: source, mode: mode}, else: source
    Application.put_env(:joseph, :repos, %{"app" => entry})
  end

  defp policy(front_matter) do
    File.mkdir_p!(Paths.get(:config))
    File.write!(Policy.path(), "---\n#{front_matter}\n---\n")
  end

  defp utc(text) do
    {:ok, at, 0} = DateTime.from_iso8601(text)
    at
  end

  defp text(workspace, more \\ ""),
    do: "---\nevery: 1h\nworkspace: #{workspace}\n#{more}---\nAdd a line to the log.\n"

  defp write(id, workspace, more \\ ""), do: Schedules.write(id, text(workspace, more))

  # Puts a file in the folder as an editor would, with no check.
  defp by_hand(id, text) do
    dir = Path.join(Paths.get(:vault), "schedules")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, id <> ".md"), text)
    Schedules.reload()
  end

  defp file(id), do: File.read!(Path.join([Paths.get(:vault), "schedules", id <> ".md"]))

  defp create(coordinator, workspace, more \\ %{}) do
    args = %{"id" => "log", "every" => "1h", "prompt" => "Add a line.", "workspace" => workspace}
    Tools.call(coordinator, "create_schedule", Map.merge(args, more))
  end

  # Fires every schedule once. One that create_schedule made has its next
  # firing already and is due by 10:00. One written as a file is planned
  # by the first round and fires an hour on.
  defp fire do
    case fire_again("2027-07-01T10:00:00Z") do
      [] -> fire_again("2027-07-01T11:00:00Z")
      outcomes -> outcomes
    end
  end

  defp fire_again(at) do
    outcomes = Scheduler.run(utc(at))
    for task <- Tasks.list_tasks(), do: settled(task)
    outcomes
  end

  # A task on the direct lane is `starting` while its checkout is made ready.
  defp settled(task) do
    wait_for(fn ->
      session = Sessions.get_session(task.id)
      session.status not in ["queued", "starting"] && session
    end)
  end

  defp wait_for(fun, tries \\ 400) do
    case fun.() do
      falsy when falsy in [nil, false] and tries > 0 ->
        Process.sleep(25)
        wait_for(fun, tries - 1)

      result ->
        result
    end
  end

  defp workspace_of(task), do: Workspaces.get(task.workspace_id)

  defp reports(coordinator, type) do
    coordinator.id
    |> Sessions.list_inputs()
    |> Enum.map(&Jason.decode!(&1.body))
    |> Enum.filter(&(&1["type"] == type))
  end

  defp listed(coordinator, id) do
    {:ok, %{schedules: schedules}} = Tools.call(coordinator, "list_schedules", %{})
    Enum.find(schedules, &(&1.id == id))
  end

  describe "in a mixed repository" do
    test "a schedule that names the direct lane starts its task there",
         %{coordinator: coordinator} do
      assert {:ok, %{schedule: schedule}} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "direct"})

      assert schedule.workspace == %{type: "repo", repo: "app", lane: "direct"}
      assert schedule.problem == nil
      assert listed(coordinator, "log").workspace.lane == "direct"

      assert fire() == [{"log", "started"}]
      assert [task] = Tasks.list_tasks()
      assert task.origin == "schedule/log"
      assert Sessions.get_session(task.id).status == "running"
      assert %Workspace{lane: "direct", branch: "main"} = workspace_of(task)
    end

    test "a schedule that names the branch lane gets a branch", %{coordinator: coordinator} do
      assert {:ok, _} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "branch"})

      assert fire() == [{"log", "started"}]
      assert [task] = Tasks.list_tasks()
      assert %Workspace{lane: nil, branch: "log"} = workspace_of(task)
    end

    test "a schedule that names no lane takes the branch lane, as before",
         %{coordinator: coordinator} do
      assert {:ok, %{schedule: schedule}} =
               create(coordinator, %{"type" => "repo", "repo" => "app"})

      assert schedule.workspace == %{type: "repo", repo: "app"}
      refute file("log") =~ "lane"

      assert fire() == [{"log", "started"}]
      assert [task] = Tasks.list_tasks()
      assert %Workspace{lane: nil, branch: "log"} = workspace_of(task)
    end

    test "a file written before there were lanes means what it did" do
      by_hand("old", text("{ type: repo, repo: app, branch: deps }"))

      assert %Schedule{workspace: %{type: "repo", repo: "app", branch: "deps"}} =
               Schedules.get("old")

      assert Schedules.problem(Schedules.get("old")) == nil

      assert fire() == [{"old", "started"}]
      assert [task] = Tasks.list_tasks()
      assert %Workspace{lane: nil, branch: "deps"} = workspace_of(task)
    end
  end

  describe "in a repository of mode direct" do
    setup do
      repos("direct")
    end

    test "a schedule takes the direct lane, named or not", %{coordinator: coordinator} do
      assert {:ok, _} = create(coordinator, %{"type" => "repo", "repo" => "app"})

      assert {:ok, _} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "direct"}, %{
                 "id" => "named",
                 "overlap" => "queue"
               })

      assert fire() == [{"log", "started"}, {"named", "joined"}]
      assert [task] = Tasks.list_tasks()
      assert %Workspace{lane: "direct"} = workspace_of(task)
    end

    test "the branch lane is refused when the schedule is made", %{coordinator: coordinator} do
      assert {:error, message} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "branch"})

      assert message =~ "nothing was made"
      assert message =~ "the repository app is in git mode direct"
      assert message =~ "there are no task branches"

      assert {:error, message} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "branch" => "deps"})

      assert message =~ "the repository app is in git mode direct"
      assert Schedules.list() == []
    end
  end

  describe "in a repository of mode branch" do
    setup do
      repos("branch")
    end

    test "a schedule that names no lane, or the branch lane, gets a branch",
         %{coordinator: coordinator} do
      assert {:ok, _} = create(coordinator, %{"type" => "repo", "repo" => "app"})

      assert {:ok, _} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "branch"}, %{
                 "id" => "named"
               })

      assert fire() == [{"log", "started"}, {"named", "started"}]
      assert [one, two] = Tasks.list_tasks()
      assert %Workspace{lane: nil} = workspace_of(one)
      assert %Workspace{lane: nil} = workspace_of(two)
    end

    test "the direct lane is refused when the schedule is made, in start_task's words",
         %{coordinator: coordinator} do
      workspace = %{"type" => "repo", "repo" => "app", "lane" => "direct"}
      assert {:error, message} = create(coordinator, workspace)

      assert {:error, from_start_task} =
               Tools.call(coordinator, "start_task", %{"brief" => "a", "workspace" => workspace})

      assert message =~ "nothing was made"
      assert message =~ from_start_task
      assert message =~ "the repository app is in git mode branch"
      assert Schedules.list() == []
      assert Tasks.list_tasks() == []
    end

    test "the policy's git_mode closes the lane the same way", %{coordinator: coordinator} do
      repos(nil)
      policy("workspaces:\n  git_mode: branch")

      assert {:error, message} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "direct"})

      assert message =~ "the repository app is in git mode branch"
    end
  end

  describe "a lane that no schedule can have" do
    test "is refused whatever the mode", %{coordinator: coordinator} do
      assert {:error, message} = create(coordinator, %{"type" => "scratch", "lane" => "direct"})
      assert message =~ "workspace of type scratch has no lane"

      assert {:error, message} =
               create(coordinator, %{"type" => "named", "name" => "notes", "lane" => "direct"})

      assert message =~ "workspace of type named has no lane"

      assert {:error, message} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "trunk"})

      assert message =~ ~s(lane must be branch or direct, not "trunk")

      assert {:error, message} =
               create(coordinator, %{
                 "type" => "repo",
                 "repo" => "app",
                 "lane" => "direct",
                 "branch" => "side"
               })

      assert message =~ "the direct lane works on the repository's default branch"
      assert Schedules.list() == []
    end

    test "in a file written by hand puts the file out of use, with the reason" do
      by_hand("trunk", text("{ type: repo, repo: app, lane: trunk }"))
      by_hand("scratch", text("{ type: scratch, lane: direct }"))

      assert Schedules.list() == []

      assert %{"trunk.md" => [trunk], "scratch.md" => [scratch]} = Schedules.problems()
      assert trunk =~ "workspace.lane must be branch or direct"
      assert scratch =~ "workspace of type scratch has no lane"
      assert fire() == []
    end
  end

  describe "a lane the repository's mode does not allow" do
    test "in a file written by hand fails each firing, and says so before one comes",
         %{coordinator: coordinator} do
      repos("branch")
      by_hand("log", text("{ type: repo, repo: app, lane: direct }"))

      assert %Schedule{workspace: %{lane: "direct"}} = Schedules.get("log")
      assert listed(coordinator, "log").problem =~ "the repository app is in git mode branch"
      assert [%{problem: "the repository app" <> _}] = Schedules.overview()

      assert fire() == [{"log", "failed"}]
      assert Tasks.list_tasks() == []
      assert Workspaces.list() == []

      assert [%{"schedule" => %{"id" => "log"}, "payload" => payload}] =
               reports(coordinator, "schedule_failed")

      assert payload["error"] =~ "the repository app is in git mode branch"
      assert payload["failures"] == 1
    end

    test "after the mode was changed underneath the schedule: it fails, is reported and pauses",
         %{coordinator: coordinator} do
      assert {:ok, _} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "direct"})

      assert listed(coordinator, "log")[:problem] == nil
      repos("branch")
      assert listed(coordinator, "log").problem =~ "the repository app is in git mode branch"

      assert fire() == [{"log", "failed"}]
      assert fire_again("2027-07-01T11:00:00Z") == [{"log", "failed"}]
      assert fire_again("2027-07-01T12:00:00Z") == [{"log", "failed"}]
      assert Tasks.list_tasks() == []

      # Pausing does not ask whether the lane is allowed.
      assert Schedules.get("log").paused
      assert [_, _, %{"payload" => last}] = reports(coordinator, "schedule_failed")
      assert %{"failures" => 3, "paused" => true, "error" => error} = last
      assert error =~ "mode would have to be mixed or direct"

      # Taking the lane off mends it.
      assert {:ok, _} = Schedules.set("log", "lane", nil)
      assert {:ok, _} = Schedules.set("log", "paused", false)
      assert listed(coordinator, "log")[:problem] == nil
      Scheduler.run(utc("2027-07-01T14:00:00Z"))
      assert fire_again("2027-07-01T15:00:00Z") == [{"log", "started"}]
      assert [task] = Tasks.list_tasks()
      assert %Workspace{lane: nil, branch: "log"} = workspace_of(task)
    end

    test "the other way round: a branch lane in a repository that became direct",
         %{coordinator: coordinator} do
      assert {:ok, _} =
               create(coordinator, %{"type" => "repo", "repo" => "app", "lane" => "branch"})

      repos("direct")
      assert listed(coordinator, "log").problem =~ "the repository app is in git mode direct"
      assert fire() == [{"log", "failed"}]
      assert [%{"payload" => %{"error" => error}}] = reports(coordinator, "schedule_failed")
      assert error =~ "there are no task branches"
      assert Tasks.list_tasks() == []
    end
  end

  describe "changing a schedule's lane" do
    test "rewrites the workspace and leaves the rest of the file" do
      {:ok, _} = write("log", "{ type: repo, repo: app }", "report: interrupt   # loudly\n")

      assert {:ok, %Schedule{workspace: %{type: "repo", repo: "app", lane: "direct"}}} =
               Schedules.set("log", "lane", "direct")

      assert file("log") =~ ~s(workspace: {"type":"repo","repo":"app","lane":"direct"}\n)
      assert file("log") =~ "report: interrupt   # loudly\n"
      assert %Schedule{report: "interrupt", trigger: {:every, 3600}} = Schedules.get("log")

      assert {:ok, %Schedule{workspace: %{lane: "branch"}}} =
               Schedules.set("log", "lane", "branch")

      assert {:ok, %Schedule{workspace: workspace}} = Schedules.set("log", "lane", nil)
      assert workspace == %{type: "repo", repo: "app"}
    end

    test "works on a workspace written over several lines" do
      by_hand(
        "log",
        "---\nevery: 1h\nworkspace:\n  type: repo\n  repo: app\n  branch: deps\nreport: interrupt\n---\nDo it.\n"
      )

      assert {:ok, %Schedule{workspace: workspace, report: "interrupt"}} =
               Schedules.set("log", "lane", "branch")

      assert workspace == %{type: "repo", repo: "app", branch: "deps", lane: "branch"}
      refute file("log") =~ "  type: repo"
    end

    test "is refused for a lane the mode does not allow, and for a workspace with no lane" do
      repos("branch")
      {:ok, _} = write("log", "{ type: repo, repo: app }")
      {:ok, _} = write("notes", "{ type: scratch }")
      before = file("log")

      assert {:error, {:invalid_schedule, [problem]}} = Schedules.set("log", "lane", "direct")
      assert problem =~ "the repository app is in git mode branch"
      assert file("log") == before

      assert {:error, {:invalid_schedule, [problem]}} = Schedules.set("notes", "lane", "direct")
      assert problem =~ "only a schedule whose workspace is a repository has a lane"

      assert {:error, :not_found} = Schedules.set("nobody", "lane", "direct")
    end

    test "is refused when the schedule names a branch, which the direct lane does not take" do
      {:ok, _} = write("log", "{ type: repo, repo: app, branch: deps }")

      assert {:error, {:invalid_schedule, [problem]}} = Schedules.set("log", "lane", "direct")
      assert problem =~ "so it takes no branch"
    end
  end

  describe "a firing that finds the direct lane taken" do
    setup %{coordinator: coordinator} do
      {:ok, %{task: task}} =
        Tasks.delegate(coordinator, %{
          brief: "the brief",
          name: "by-hand",
          workspace: %{type: "repo", repo: "app", lane: "direct"}
        })

      %{occupant: settled(task)}
    end

    test "sends its brief to the session there, as the policy has it by default",
         %{occupant: occupant} do
      {:ok, _} = write("log", "{ type: repo, repo: app, lane: direct }")

      assert fire() == [{"log", "joined"}]
      assert [_one] = Tasks.list_tasks()

      assert ["the brief", "Add a line to the log."] =
               for(input <- Sessions.list_inputs(occupant.id), do: input.body)
    end

    test "waits behind it as a session of its own under reuse: new", %{occupant: occupant} do
      policy("delegation:\n  reuse: new")
      {:ok, _} = write("log", "{ type: repo, repo: app, lane: direct }")

      Scheduler.run(utc("2027-07-01T10:00:00Z"))
      assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"log", "queued"}]
      assert [_occupant, waiting] = Tasks.list_tasks()
      assert waiting.origin == "schedule/log"
      assert waiting.status == "queued"
      assert waiting.workspace_id == occupant.workspace_id

      # The firing after that is the schedule's own overlap, which skips.
      assert Scheduler.run(utc("2027-07-01T12:00:00Z")) == [{"log", "skipped_overlap"}]

      {:ok, _} = Tasks.complete_task(occupant, %{outcome: "done"})
      assert %{status: "running"} = settled(waiting)
    end

    test "starts nothing under when_busy: ask, and Joseph is told which task is there",
         %{coordinator: coordinator, occupant: occupant} do
      policy("delegation:\n  when_busy: ask")
      {:ok, _} = write("log", "{ type: repo, repo: app, lane: direct }", "report: interrupt\n")

      assert fire() == [{"log", "skipped_busy"}]
      assert [_one] = Tasks.list_tasks()
      assert [_brief] = Sessions.list_inputs(occupant.id)

      assert [%{"schedule" => schedule, "payload" => payload}] =
               reports(coordinator, "schedule_skipped")

      assert schedule == %{"id" => "log", "report" => "interrupt"}
      assert payload["reason"] == "busy"
      assert payload["rule"] == "delegation.when_busy=ask"
      assert payload["task"] == %{"id" => occupant.id, "name" => "by-hand"}
      assert payload["message"] =~ "send_to_task"

      assert [%{last_outcome: "skipped_busy", next_run_at: next}] = Schedules.overview()
      assert DateTime.truncate(next, :second) == utc("2027-07-01T12:00:00Z")

      # The lane is free again by the next firing, which goes ahead.
      {:ok, _} = Tasks.complete_task(occupant, %{outcome: "done"})
      assert fire_again("2027-07-01T12:00:00Z") == [{"log", "started"}]
    end

    # Reviews of PR #241, M1 and N1: the report named the task raw.
    test "names the task there masked", %{coordinator: coordinator, occupant: occupant} do
      occupant
      |> Ecto.Changeset.change(name: "by-hand password: swordfish")
      |> Joseph.Repo.update!()

      policy("delegation:\n  when_busy: ask")
      {:ok, _} = write("log", "{ type: repo, repo: app, lane: direct }")

      assert fire() == [{"log", "skipped_busy"}]

      assert [%{"payload" => %{"task" => task}}] = reports(coordinator, "schedule_skipped")
      assert task == %{"id" => occupant.id, "name" => "by-hand password: [redacted]"}
    end

    test "does not hold up a schedule on the branch lane of the same repository" do
      {:ok, _} = write("side", "{ type: repo, repo: app, lane: branch }")
      assert fire() == [{"side", "started"}]
    end
  end

  describe "what Joseph is told" do
    test "its instructions say that a schedule can name a lane, and what a skipped firing is" do
      instructions = Joseph.Coordinator.instructions()

      assert instructions =~ "A schedule whose workspace is a repository can name a lane"
      assert instructions =~ "in a mixed repository the runs take the branch lane"
      assert instructions =~ "A schedule_skipped report means"
    end

    test "create_schedule describes the lane", %{coordinator: coordinator} do
      [tool] = for %{name: "create_schedule"} = tool <- Tools.list(coordinator), do: tool
      lane = tool.inputSchema.properties.workspace.properties.lane

      assert lane.enum == ["branch", "direct"]
      assert lane.description =~ "which in a repository of mode mixed is branch"
    end
  end
end
