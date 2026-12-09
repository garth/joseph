defmodule Joseph.TaskSearchTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace

  setup do
    stop_sessions_on_exit()
    :ok
  end

  defp task(name, workspace \\ nil) do
    attrs = if workspace, do: %{name: name, workspace_id: workspace.id}, else: %{name: name}
    create_session(attrs)
  end

  defp repo(repo, branch),
    do: Repo.insert!(%Workspace{type: "repo", repo: repo, branch: branch, path: "/nowhere"})

  defp named(name),
    do:
      Repo.insert!(%Workspace{type: "named", vault_path: "workspaces/" <> name, path: "/nowhere"})

  defp found(search, opts \\ []) do
    [search: search, order: :newest]
    |> Keyword.merge(opts)
    |> Tasks.list_tasks()
    |> Enum.map(& &1.name)
    |> Enum.sort()
  end

  test "finds the name, the repository, the branch and a named workspace" do
    task("Fix the login page")
    task("in a repo", repo("joseph", "task-list-search"))
    task("in a named workspace", named("garden-notes"))
    task("elsewhere")

    assert found("login") == ["Fix the login page"]
    assert found("joseph") == ["in a repo"]
    assert found("list-search") == ["in a repo"]
    assert found("garden") == ["in a named workspace"]
    # The vault's folder is not part of what a card shows.
    assert found("workspaces") == []
    assert found("nothing like it") == []
  end

  test "case does not matter" do
    task("Fix the Login page", repo("Joseph", "Feature"))

    assert found("LOGIN") == ["Fix the Login page"]
    assert found("joSEPH") == ["Fix the Login page"]
    assert found("feature") == ["Fix the Login page"]
  end

  test "every word has to be found, each in any of the fields" do
    task("search box", repo("joseph", "task-list-search"))
    task("search box", repo("site", "main"))

    assert found("joseph box") == ["search box"]
    assert found("box joseph main") == []
    assert found("  ") == ["search box", "search box"]
  end

  test "LIKE wildcards in the text are plain characters" do
    task("100% done")
    task("1000 done")
    task("snake_case")
    task("snakeXcase")
    task(~S"back\slash")

    assert found("100%") == ["100% done"]
    assert found("e_c") == ["snake_case"]
    assert found("%") == ["100% done"]
    assert found("_") == ["snake_case"]
    assert found(~S"k\s") == [~S"back\slash"]
  end

  test "archived tasks are found only when archived tasks are included" do
    task("live report")
    old = task("old report")
    {:ok, _} = Sessions.cancel(old.id)
    {:ok, _} = Sessions.archive(old.id)

    assert found("report") == ["live report"]
    assert found("report", include_archived: true) == ["live report", "old report"]
    assert Tasks.count_tasks(search: "report") == 1
    assert Tasks.count_tasks(search: "report", include_archived: true) == 2
  end

  test "the search pages like the whole list" do
    for n <- 1..25, do: task("match #{n}")
    task("other")

    assert Tasks.count_tasks(search: "match") == 25
    assert length(Tasks.list_tasks(search: "match", limit: 20)) == 20
    assert length(Tasks.list_tasks(search: "match", limit: 20, offset: 20)) == 5
  end

  test "status is not searched" do
    task("a task")

    assert found("queued") == []
  end
end
