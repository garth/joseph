defmodule Joseph.ProjectsTest do
  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Projects
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace

  import Joseph.SessionHelpers, only: [create_session: 0, create_session: 1, running_session: 1]

  setup do
    Fake.observe()
    Application.put_env(:joseph, :repos, %{"app" => "/nowhere/app", "site" => "/nowhere/site"})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(Joseph.Paths.get(:config))
    end)

    :ok
  end

  defp workspace(attrs), do: Repo.insert!(struct(Workspace, attrs))

  # A running task in a worktree of `repo`, made without git.
  defp task_in(repo, attrs \\ %{}) do
    workspace =
      workspace(%{
        type: "repo",
        repo: repo,
        branch: "b-#{System.unique_integer()}",
        path: "/nowhere/worktree"
      })

    running_session(Map.merge(%{workspace_id: workspace.id}, attrs))
  end

  defp coordinator do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    Sessions.get_session(session.id)
  end

  defp notified(coordinator) do
    for %{type: "user_notified", payload: payload} <- Sessions.list_events(coordinator.id),
        do: {payload["message"], payload["projects"]}
  end

  describe "of/1" do
    test "is the repository or the named workspace, and nothing else" do
      assert Projects.of(workspace(%{type: "repo", repo: "app", branch: "x"})) == "app"

      assert Projects.of(workspace(%{type: "named", vault_path: "workspaces/research/espresso"})) ==
               "research/espresso"

      assert Projects.of(workspace(%{type: "scratch", path: "/tmp/s"})) == nil
      assert Projects.of(workspace(%{type: "none"})) == nil
      assert Projects.of(nil) == nil

      assert Projects.of(task_in("site")) == "site"
      assert Projects.of(create_session()) == nil
    end
  end

  describe "colour/1" do
    test "is the same every time and within the palette" do
      for name <- ["app", "site", "research/espresso", "something else"] do
        colour = Projects.colour(name)
        assert colour in 1..Projects.colours()
        assert Projects.colour(name) == colour
      end
    end

    test "does not depend on the repositories for a name that collides with none" do
      colour = Projects.colour("notes")
      Application.put_env(:joseph, :repos, %{})
      free = Projects.colour("notes")
      Application.put_env(:joseph, :repos, %{"app" => "/nowhere/app", "site" => "/nowhere/site"})

      # Either it kept its own colour, or a repository had it and it moved on.
      assert colour == free or free in [Projects.colour("app"), Projects.colour("site")]
    end

    test "gives listed repositories different colours, as far as the colours go" do
      names = for n <- 1..Projects.colours(), do: "repo-#{n}"
      Application.put_env(:joseph, :repos, Map.new(names, &{&1, "/nowhere/" <> &1}))

      colours = Enum.map(names, &Projects.colour/1)
      assert Enum.sort(colours) == Enum.to_list(1..Projects.colours())

      # Another name still gets a colour when every one is taken.
      assert Projects.colour("one more") in 1..Projects.colours()
    end

    test "keeps another name off a listed repository's colour while one is free" do
      taken = [Projects.colour("app"), Projects.colour("site")]

      for n <- 1..40 do
        refute Projects.colour("workspace-#{n}") in taken
      end
    end
  end

  describe "about/1" do
    test "takes task IDs, task names and project names" do
      task = task_in("app", %{name: "fix-login"})
      workspace(%{type: "named", vault_path: "workspaces/research/espresso"})

      assert Projects.about([task.id]) == ["app"]
      assert Projects.about(["fix-login"]) == ["app"]
      assert Projects.about(["site", "research/espresso"]) == ["site", "research/espresso"]
      assert Projects.about("site") == ["site"]
      assert Projects.about([task.id, "app", " site "]) == ["app", "site"]
    end

    test "leaves out what is not a project" do
      scratch = create_session()

      assert Projects.about([scratch.id, "made up", "", 7, Ecto.UUID.generate()]) == []
      assert Projects.about([]) == []
      assert Projects.about(%{}) == []
    end
  end

  describe "notify_user" do
    test "stores the projects Joseph names" do
      coordinator = coordinator()
      task = task_in("app")

      assert {:ok, %{event: %{payload: %{"projects" => ["app"]}}}} =
               Tools.call(coordinator, "notify_user", %{
                 "message" => "Done.",
                 "about" => [task.id]
               })

      assert {:ok, %{event: %{payload: %{"projects" => ["site", "app"]}}}} =
               Tools.call(coordinator, "notify_user", %{
                 "message" => "Both.",
                 "about" => ["site", task.id]
               })

      about = Enum.find(Tools.list(coordinator), &(&1.name == "notify_user")).inputSchema
      assert about.properties.about.type == "array"
      assert about.required == ["message"]
    end

    test "an empty list means no project, whatever the turn is about" do
      coordinator = coordinator()
      task = task_in("app", %{parent_id: coordinator.id})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

      {:ok, _} = Tasks.notify_user(coordinator, "Unrelated.", [])
      assert [{"Unrelated.", []}] = notified(coordinator)
    end

    test "without about, a message that answers a task's report has that task's project" do
      coordinator = coordinator()
      task = task_in("app", %{parent_id: coordinator.id})

      {:ok, _} = Tasks.notify_user(coordinator, "Nothing yet.")
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      {:ok, _} = Tasks.notify_user(coordinator, "The task is finished.")

      assert [{"Nothing yet.", []}, {"The task is finished.", ["app"]}] = notified(coordinator)
    end

    test "without about, a message has the projects of the tasks started in the turn" do
      coordinator = coordinator()
      before = task_in("site", %{parent_id: coordinator.id})

      {:ok, _} = Sessions.send_input(coordinator.id, %{body: "Fix both", sender: "user"})
      task_in("app", %{parent_id: coordinator.id})
      create_session(%{parent_id: coordinator.id})

      {:ok, _} = Tasks.notify_user(coordinator, "Started.")
      assert [{"Started.", ["app"]}] = notified(coordinator)

      # The next message from the user starts a turn about nothing yet.
      :ok = Sessions.signal(coordinator.id, "turn_ended")
      {:ok, _} = Sessions.send_input(coordinator.id, %{body: "Thanks", sender: "user"})
      {:ok, _} = Tasks.notify_user(coordinator, "You're welcome.")

      assert [_, {"You're welcome.", []}] = notified(coordinator)
      assert before.id
    end

    test "a reply passed on from the terminal is given its projects the same way" do
      coordinator = coordinator()
      task = task_in("app", %{parent_id: coordinator.id})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

      :ok =
        Sessions.signal(coordinator.id, "turn_ended", %{
          "last_assistant_message" => "It is finished."
        })

      assert [{"It is finished.", ["app"]}] = notified(coordinator)
    end
  end

  describe "the tasks a message is about" do
    defp tasks_notified(coordinator) do
      for %{type: "user_notified", payload: payload} <- Sessions.list_events(coordinator.id),
          do: {payload["message"], payload["tasks"]}
    end

    test "are the tasks named in about, by ID or by name, and no project" do
      coordinator = coordinator()
      task = task_in("app")
      other = task_in("site", %{name: "tidy the site"})

      {:ok, _} =
        Tasks.notify_user(coordinator, "Both.", [task.id, "tidy the site", "app", "nothing"])

      {:ok, _} = Tasks.notify_user(coordinator, "The project.", ["app"])
      {:ok, _} = Tasks.notify_user(coordinator, "Joseph itself.", [coordinator.id])

      assert [{"Both.", [task_id, other_id]}, {"The project.", []}, {"Joseph itself.", []}] =
               tasks_notified(coordinator)

      assert {task_id, other_id} == {task.id, other.id}
    end

    test "are guessed from the turn when about is left out, as the projects are" do
      coordinator = coordinator()
      reporter = task_in("app", %{parent_id: coordinator.id})
      {:ok, _} = Tasks.complete_task(reporter, %{outcome: "done"})
      started = create_session(%{parent_id: coordinator.id})

      {:ok, _} = Tasks.notify_user(coordinator, "Done, and started another.")

      assert [{_, tasks}] = tasks_notified(coordinator)
      assert tasks == [reporter.id, started.id]
    end

    test "are guessed the same way for a reply passed on from the terminal" do
      coordinator = coordinator()
      task = task_in("app", %{parent_id: coordinator.id})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

      :ok =
        Sessions.signal(coordinator.id, "turn_ended", %{
          "last_assistant_message" => "It is finished."
        })

      assert [{"It is finished.", [id]}] = tasks_notified(coordinator)
      assert id == task.id
    end
  end
end
