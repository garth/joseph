defmodule Joseph.MemoryInstructionsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness
  alias Joseph.Memory
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace

  @memory """
  ---
  name: tests
  description: The tests need tmux
  type: project
  source: task
  ---

  The tests tagged tmux need tmux installed.
  """

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-meminst-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders,
      coordinator: Path.join(root, "coordinator"),
      repos: Path.join(root, "repos")
    )

    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)

      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator", harness: "fake"})
    workspace = Repo.insert!(%Workspace{type: "repo", repo: "app", branch: "b", path: root})

    on_repo =
      running_session(%{
        parent_id: coordinator.id,
        workspace_id: workspace.id,
        harness: "fake",
        name: "on-repo"
      })

    elsewhere = running_session(%{parent_id: coordinator.id, harness: "fake", name: "elsewhere"})
    %{coordinator: coordinator, on_repo: on_repo, elsewhere: elsewhere}
  end

  describe "Joseph's instructions" do
    test "carry the memory rules and the index", %{coordinator: coordinator} do
      empty = Coordinator.instructions(coordinator)
      assert empty =~ "Your memory\n"
      assert empty =~ "Your memory is empty"
      assert empty =~ "AGENTS.md wins"

      {:ok, _} =
        Memory.write(:joseph, "MEMORY.md", "- [British English](british.md) — spelling\n")

      {:ok, _} = Memory.write({:repo, "app"}, "tests.md", @memory)

      text = Coordinator.instructions(coordinator)
      assert text =~ "- [British English](british.md) — spelling"
      assert text =~ "Repositories with a memory, and how many memories each holds: app (1)"

      # The memory comes after the guidance from AGENTS.md.
      {guidance, _} = :binary.match(text, "Your guidance from AGENTS.md")
      {memory, _} = :binary.match(text, "Your memory\n")
      assert memory > guidance

      assert Harness.context(coordinator).memory == true
    end

    test "say nothing of memory while it is off", %{coordinator: coordinator} do
      Memory.put_enabled(false)
      refute Coordinator.instructions(coordinator) =~ "Your memory"
      assert Harness.context(coordinator).memory == false
    end
  end

  describe "a worker's instructions" do
    test "carry its repository's index", %{on_repo: on_repo, elsewhere: elsewhere} do
      assert Harness.context(on_repo).instructions =~
               "Joseph keeps a memory for the repository app"

      assert Harness.context(on_repo).instructions =~ "It holds nothing yet."

      {:ok, _} = Memory.write({:repo, "app"}, "MEMORY.md", "- [Tests](tests.md) — tmux\n")
      text = Harness.context(on_repo).instructions
      assert text =~ "Its index, /memories/MEMORY.md:\n\n- [Tests](tests.md) — tmux"
      assert text =~ "memory_suggestions"

      refute Harness.context(elsewhere).instructions =~ "Joseph keeps a memory"

      Memory.put_enabled(false)
      refute Harness.context(on_repo).instructions =~ "Joseph keeps a memory"
    end
  end

  describe "suggestions from a task" do
    test "go to Joseph with the repository's name", %{coordinator: c, on_repo: on_repo} do
      assert {:ok, _} =
               Tasks.complete_task(on_repo, %{
                 outcome: "Done",
                 memory_suggestions: ["The tests need tmux."],
                 unpushed_reason: "a test"
               })

      assert %{"payload" => payload} = last_report(c)
      assert payload["memory_suggestions"] == ["The tests need tmux."]
      assert payload["repo"] == "app"
    end

    test "are dropped for a task on no repository", %{coordinator: c, elsewhere: elsewhere} do
      assert {:ok, _} =
               Tasks.complete_task(elsewhere, %{
                 outcome: "Done",
                 memory_suggestions: ["Something."]
               })

      assert %{"payload" => payload} = last_report(c)
      refute Map.has_key?(payload, "memory_suggestions")
    end
  end

  defp last_report(coordinator) do
    coordinator.id
    |> Sessions.list_inputs()
    |> List.last()
    |> Map.fetch!(:body)
    |> Jason.decode!()
  end
end
