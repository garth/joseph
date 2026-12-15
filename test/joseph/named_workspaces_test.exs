defmodule Joseph.NamedWorkspacesTest do
  # `named` and `none` workspaces, and promoting a scratch area.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Vault
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  setup do
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Paths.get(:vault)) end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  defp last_event(session, type) do
    session.id |> Sessions.list_events() |> Enum.filter(&(&1.type == type)) |> List.last()
  end

  defp named(name), do: %{type: "named", name: name}

  defp finish_and_archive(coordinator, task) do
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    {:ok, _} = Tasks.archive_task(coordinator, task.id)
  end

  describe "named workspaces" do
    test "a task works in a directory in the vault", %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: named("research/espresso")})

      assert %Workspace{type: "named", path: path, vault_path: vault_path, ttl: nil} =
               Workspaces.get(task.workspace_id)

      assert vault_path == "workspaces/research/espresso"
      assert path == Path.join(Paths.get(:vault), "workspaces/research/espresso")
      assert File.dir?(path)

      assert %{cwd: ^path, trust_dir: trust_dir} = Harness.context(task)
      assert trust_dir == Vault.dir(:workspaces)
    end

    test "archiving the task leaves the directory, and says nothing of it",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: named("notes")})
      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "found.md"), "a grinder matters most\n")

      finish_and_archive(coordinator, task)

      assert File.read!(Path.join(workspace.path, "found.md")) == "a grinder matters most\n"
      assert %Workspace{removed_at: nil} = Workspaces.get(workspace.id)
      refute "workspace_removed" in types(task)
      refute "workspace_kept" in types(task)
      assert Workspaces.sweep() == []
    end

    test "a later task finds the same workspace and its files", %{coordinator: coordinator} do
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: named("notes")})
      workspace = Workspaces.get(first.workspace_id)
      File.write!(Path.join(workspace.path, "found.md"), "kept")
      finish_and_archive(coordinator, first)

      {:ok, second} = Tasks.start_task(coordinator, %{brief: "b", workspace: named("notes")})

      assert second.id != first.id
      assert second.workspace_id == workspace.id
      assert File.read!(Path.join(Harness.context(second).cwd, "found.md")) == "kept"
    end

    test "a request for a workspace a session holds joins that session",
         %{coordinator: coordinator} do
      {:ok, %{task: first, decision: "started"}} =
        Tasks.delegate(coordinator, %{brief: "a", workspace: named("notes")})

      assert {:ok, %{task: joined, decision: "joined", rule: "delegation.when_busy=queue"}} =
               Tasks.delegate(coordinator, %{brief: "b", workspace: named("notes")})

      assert joined.id == first.id
      assert length(Tasks.list_tasks()) == 1
    end

    test "a directory the user deleted is made again", %{coordinator: coordinator} do
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: named("notes")})
      workspace = Workspaces.get(first.workspace_id)
      finish_and_archive(coordinator, first)
      File.rm_rf!(workspace.path)

      {:ok, second} = Tasks.start_task(coordinator, %{brief: "b", workspace: named("notes")})

      assert second.workspace_id == workspace.id
      assert File.dir?(workspace.path)
    end

    test "a folder already in the vault is taken up as it is", %{coordinator: coordinator} do
      dir = Path.join(Vault.dir(:workspaces), "recipes")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "bread.md"), "flour")

      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: named("recipes")})

      assert Workspaces.get(task.workspace_id).path == dir
      assert File.read!(Path.join(dir, "bread.md")) == "flour"
    end

    test "names that would leave the vault or hide a file are refused",
         %{coordinator: coordinator} do
      start = fn name -> Tasks.start_task(coordinator, %{brief: "a", workspace: named(name)}) end

      for name <- [
            "../outside",
            "a/../../b",
            "/etc",
            "",
            "a//b",
            "a/",
            ".hidden",
            "a/.git",
            "with space",
            "-rf",
            "a\nb",
            String.duplicate("a", 201)
          ] do
        assert {:error, {:invalid_workspace_name, ^name}} = start.(name)
      end

      assert {:error, :name_required} = start.(nil)
      assert Tasks.list_tasks() == []
      assert Workspaces.list() == []
      refute File.exists?(Path.join(Paths.get(:vault), "outside"))
    end

    test "a name that passes through a link is refused", %{coordinator: coordinator} do
      outside = Path.join(System.tmp_dir!(), "joseph-test/outside-#{System.unique_integer()}")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)
      File.ln_s!(outside, Path.join(Vault.dir(:workspaces), "link"))

      for name <- ["link", "link/inside"] do
        assert {:error, {:invalid_workspace_name, ^name}} =
                 Tasks.start_task(coordinator, %{brief: "a", workspace: named(name)})
      end

      assert File.ls!(outside) == []
    end

    test "one named workspace cannot be inside another", %{coordinator: coordinator} do
      {:ok, _} = Tasks.start_task(coordinator, %{brief: "a", workspace: named("research/tea")})

      assert {:error, {:name_taken, "research"}} =
               Tasks.start_task(coordinator, %{brief: "b", workspace: named("research")})

      assert {:error, {:name_taken, "research/tea/green"}} =
               Tasks.start_task(coordinator, %{
                 brief: "c",
                 workspace: named("research/tea/green")
               })

      # A sibling is fine.
      assert {:ok, _} =
               Tasks.start_task(coordinator, %{brief: "d", workspace: named("research/teapots")})
    end
  end

  describe "workspaces of type none" do
    test "a task has no workspace directory, and a place of its own to start in",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})

      assert %Workspace{type: "none", path: nil} = Workspaces.get(task.workspace_id)

      assert %{cwd: cwd, trust_dir: trust_dir} = Harness.context(task)
      assert cwd == Workspaces.private_dir(task.id)
      assert trust_dir == Paths.get(:scratch)
      assert File.ls!(cwd) == []
    end

    test "each request is a new session", %{coordinator: coordinator} do
      {:ok, %{task: first, decision: "started"}} =
        Tasks.delegate(coordinator, %{brief: "a", workspace: %{type: "none"}})

      {:ok, %{task: second, decision: "started"}} =
        Tasks.delegate(coordinator, %{brief: "b", workspace: %{type: "none"}})

      assert first.id != second.id
      assert first.workspace_id != second.workspace_id
    end

    test "archiving the task removes the place it started in", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      cwd = Harness.context(task).cwd
      File.write!(Path.join(cwd, "stray.txt"), "x")

      finish_and_archive(coordinator, task)

      refute File.exists?(cwd)
      assert %Workspace{removed_at: %DateTime{}} = Workspaces.get(task.workspace_id)
      refute "workspace_removed" in types(task)
      refute "workspace_kept" in types(task)
    end

    test "the policy can make it the default", %{coordinator: coordinator} do
      File.mkdir_p!(Paths.get(:config))
      File.write!(Policy.path(), "---\nworkspaces:\n  default: none\n---\n")
      on_exit(fn -> File.rm(Policy.path()) end)

      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert %Workspace{type: "none"} = Workspaces.get(task.workspace_id)
    end

    test "the policy cannot make a type that needs a name the default" do
      assert {:error, {:invalid_policy, [problem]}} =
               Policy.parse("---\nworkspaces:\n  default: named\n---\n")

      assert problem =~ "workspaces.default must be one of scratch, none"
    end
  end

  describe "promote_workspace" do
    setup %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "look into grinders"})
      workspace = Workspaces.get(task.workspace_id)
      File.mkdir_p!(Path.join(workspace.path, "notes"))
      File.write!(Path.join(workspace.path, "notes/burrs.md"), "flat or conical")
      %{task: task, scratch: workspace}
    end

    test "moves a finished task's scratch area into the vault",
         %{coordinator: coordinator, task: task, scratch: scratch} do
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

      assert {:ok, %Workspace{} = workspace} =
               Tasks.promote_workspace(coordinator, task.id, "research/grinders")

      assert workspace.id == scratch.id
      assert workspace.type == "named"
      assert workspace.vault_path == "workspaces/research/grinders"
      assert workspace.path == Path.join(Paths.get(:vault), "workspaces/research/grinders")
      assert workspace.ttl == nil
      assert %DateTime{} = workspace.promoted_at

      assert File.read!(Path.join(workspace.path, "notes/burrs.md")) == "flat or conical"
      refute File.exists?(scratch.path)

      assert %{"name" => "research/grinders", "from" => from, "path" => path} =
               last_event(task, "workspace_promoted").payload

      assert from == scratch.path
      assert path == workspace.path
    end

    test "the workspace outlives the task and the sweep, and later tasks use it",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      {:ok, workspace} = Tasks.promote_workspace(coordinator, task.id, "grinders")
      {:ok, _} = Tasks.archive_task(coordinator, task.id)

      far_future = DateTime.add(DateTime.utc_now(), 365, :day)
      assert Workspaces.sweep(far_future) == []
      assert File.dir?(workspace.path)
      refute "workspace_removed" in types(task)

      {:ok, later} = Tasks.start_task(coordinator, %{brief: "b", workspace: named("grinders")})
      assert later.workspace_id == workspace.id
    end

    test "is refused while a session is still at work in the area",
         %{coordinator: coordinator, task: task, scratch: scratch} do
      assert {:error, :workspace_in_use} =
               Tasks.promote_workspace(coordinator, task.id, "grinders")

      assert File.dir?(scratch.path)
      assert %Workspace{type: "scratch"} = Workspaces.get(scratch.id)
    end

    test "is refused when the name is taken", %{coordinator: coordinator, task: task} do
      {:ok, other} = Tasks.start_task(coordinator, %{brief: "b", workspace: named("grinders")})
      {:ok, _} = Tasks.complete_task(other, %{outcome: "done"})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

      assert {:error, {:name_taken, "grinders"}} =
               Tasks.promote_workspace(coordinator, task.id, "grinders")

      assert {:error, {:name_taken, "grinders/flat"}} =
               Tasks.promote_workspace(coordinator, task.id, "grinders/flat")

      # A folder the server knows nothing of is not written over either.
      File.mkdir_p!(Path.join(Vault.dir(:workspaces), "mine"))

      assert {:error, {:name_taken, "mine"}} =
               Tasks.promote_workspace(coordinator, task.id, "mine")

      assert {:error, {:invalid_workspace_name, "../x"}} =
               Tasks.promote_workspace(coordinator, task.id, "../x")
    end

    test "is refused for a workspace that is not a scratch area, or has gone",
         %{coordinator: coordinator, task: task} do
      {:ok, named_task} = Tasks.start_task(coordinator, %{brief: "b", workspace: named("tea")})
      {:ok, _} = Tasks.complete_task(named_task, %{outcome: "done"})

      assert {:error, {:not_scratch, "named"}} =
               Tasks.promote_workspace(coordinator, named_task.id, "coffee")

      finish_and_archive(coordinator, task)

      assert {:error, :workspace_removed} =
               Tasks.promote_workspace(coordinator, task.id, "grinders")

      assert {:error, :not_found} =
               Tasks.promote_workspace(coordinator, Ecto.UUID.generate(), "grinders")
    end

    test "only Joseph has the tool", %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      args = %{"task_id" => task.id, "name" => "grinders"}

      assert Tools.call(task, "promote_workspace", args) == :unknown_tool

      assert {:ok, %{workspace: %{type: "named", vault_path: "workspaces/grinders"}}} =
               Tools.call(coordinator, "promote_workspace", args)
    end
  end

  describe "through MCP" do
    test "start_task takes a named workspace and returns it", %{coordinator: coordinator} do
      assert {:ok, %{task: task}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "named", "name" => "research/espresso"}
               })

      assert task.workspace == %{type: "named", vault_path: "workspaces/research/espresso"}

      assert {:ok, %{task: %{workspace: %{path: path}}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => task.id})

      assert File.dir?(path)
    end

    test "start_task takes a workspace of type none", %{coordinator: coordinator} do
      assert {:ok, %{task: %{id: id, workspace: %{type: "none"}}}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "none"}
               })

      assert {:ok, %{task: %{workspace: %{type: "none", path: nil}}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => id})
    end

    test "errors are said in words", %{coordinator: coordinator} do
      start = fn workspace ->
        Tools.call(coordinator, "start_task", %{"brief" => "a", "workspace" => workspace})
      end

      assert {:error, "a named workspace needs a name"} = start.(%{"type" => "named"})
      assert {:error, message} = start.(%{"type" => "named", "name" => "../x"})
      assert message =~ "is not a name for a workspace"

      {:ok, %{task: task}} = start.(%{"type" => "scratch"})

      assert {:error, "a task is still at work in that workspace" <> _} =
               Tools.call(coordinator, "promote_workspace", %{
                 "task_id" => task.id,
                 "name" => "kept"
               })
    end
  end
end
