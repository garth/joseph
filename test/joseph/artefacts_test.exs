defmodule Joseph.ArtefactsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Artefacts
  alias Joseph.Artefacts.Artefact
  alias Joseph.Files
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Vault
  alias Joseph.Workspaces

  setup do
    stop_sessions_on_exit()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", name: "Grinder report"})
    workspace = Workspaces.get(task.workspace_id)

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Files.remove(task.id)
    end)

    %{coordinator: coordinator, task: task, dir: workspace.path}
  end

  defp write!(dir, relative, content) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp complete(task, artefacts) do
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", artefacts: artefacts})
    Artefacts.list(session_id: task.id) |> Enum.reverse()
  end

  defp folder(task) do
    Date.to_iso8601(Date.utc_today()) <> "/Grinder-report-" <> String.slice(task.id, 0, 8)
  end

  describe "complete_task" do
    test "copies a file from the workspace into the vault, by date and task",
         %{task: task, dir: dir} do
      write!(dir, "out/report.md", "# Grinders\n")

      assert [%Artefact{} = artefact] = complete(task, ["out/report.md"])

      assert artefact.kind == "file"
      assert artefact.path == "out/report.md"
      assert artefact.session_id == task.id
      assert artefact.workspace_id == task.workspace_id
      assert artefact.vault_path == "artefacts/" <> folder(task) <> "/out/report.md"

      copy = Artefacts.location(artefact)
      assert copy == Path.join(Paths.get(:vault), artefact.vault_path)
      assert File.read!(copy) == "# Grinders\n"
      # The task's own file stays where it was.
      assert File.exists?(Path.join(dir, "out/report.md"))
    end

    test "the copy is still there once the scratch area has gone",
         %{coordinator: coordinator, task: task, dir: dir} do
      write!(dir, "report.md", "kept")
      [artefact] = complete(task, ["report.md"])

      {:ok, _} = Tasks.archive_task(coordinator, task.id)

      refute File.exists?(dir)
      assert File.read!(Artefacts.location(artefact)) == "kept"
    end

    test "nothing is stored for a completion that is refused",
         %{coordinator: coordinator, task: task, dir: dir} do
      write!(dir, "report.md", "first")
      {:ok, _input} = Tasks.send_to_task(coordinator, task.id, "one more thing")

      assert {:error, {:unread_input, _inputs}} =
               task
               |> Tasks.complete_task(%{outcome: "done", artefacts: ["report.md"]})
               |> shown(task)

      assert Artefacts.list(session_id: task.id) == []

      # The second call completes the task, and stores the file as it is then.
      write!(dir, "report.md", "second")
      assert [%Artefact{} = artefact] = complete(task, ["report.md"])
      assert File.read!(Artefacts.location(artefact)) == "second"
    end

    test "takes an absolute path, and a summary", %{task: task, dir: dir} do
      path = write!(dir, "data.csv", "a,b\n")

      assert [%Artefact{kind: "file", path: ^path, summary: "The raw figures"} = artefact] =
               complete(task, [%{path: path, summary: "The raw figures"}])

      assert artefact.vault_path == "artefacts/" <> folder(task) <> "/data.csv"

      # The summary upstream names artefacts as strings, as it always has.
      event = task.id |> Sessions.list_events() |> Enum.find(&(&1.type == "task_completed"))
      assert event.payload["artefacts"] == [path]
    end

    test "copies a directory, leaving out links", %{task: task, dir: dir} do
      write!(dir, "site/index.html", "<h1>hi</h1>")
      write!(dir, "site/css/app.css", "body {}")
      File.ln_s!("/etc/hostname", Path.join(dir, "site/hostname"))

      assert [%Artefact{kind: "directory"} = artefact] = complete(task, ["site"])

      copy = Artefacts.location(artefact)
      assert File.read!(Path.join(copy, "index.html")) == "<h1>hi</h1>"
      assert File.read!(Path.join(copy, "css/app.css")) == "body {}"
      refute File.exists?(Path.join(copy, "hostname"))
    end

    test "copies a file from the files area, named by path or by address",
         %{task: task} do
      write!(Files.dir(task.id), "shot.png", "png")
      write!(Files.dir(task.id), "my report.html", "<p>")
      by_path = Path.join(Files.dir(task.id), "shot.png")
      by_address = Files.url(task.id, "my report.html")

      assert [%Artefact{kind: "file"} = shot, %Artefact{kind: "file"} = report] =
               complete(task, [by_path, by_address])

      assert shot.vault_path == "artefacts/" <> folder(task) <> "/shot.png"
      assert report.path == by_address
      assert report.vault_path == "artefacts/" <> folder(task) <> "/my report.html"
      assert File.read!(Artefacts.location(report)) == "<p>"
    end

    test "two files of one name are both kept", %{task: task, dir: dir} do
      write!(dir, "report.md", "from the workspace")
      write!(Files.dir(task.id), "report.md", "from the files area")

      assert [first, second] =
               complete(task, ["report.md", Files.url(task.id, "report.md")])

      assert first.vault_path == "artefacts/" <> folder(task) <> "/report.md"
      assert second.vault_path == "artefacts/" <> folder(task) <> "/report-2.md"
      assert File.read!(Artefacts.location(first)) == "from the workspace"
      assert File.read!(Artefacts.location(second)) == "from the files area"
    end

    test "records a web address as a link and other text as a note", %{task: task} do
      assert [
               %Artefact{kind: "link", path: "https://example.com/pr/12", vault_path: nil},
               %Artefact{kind: "note", path: "The branch fix-login", vault_path: nil},
               %Artefact{kind: "note", path: "missing.txt", vault_path: nil}
             ] =
               complete(task, ["https://example.com/pr/12", "The branch fix-login", "missing.txt"])

      assert File.ls(Vault.dir(:artefacts)) == {:ok, []}
    end

    test "copies nothing from outside the task's own directories", %{task: task, dir: dir} do
      secret = write!(Path.join(System.tmp_dir!(), "joseph-test/elsewhere"), "key", "secret")
      on_exit(fn -> File.rm_rf!(Path.dirname(secret)) end)

      File.ln_s!(secret, Path.join(dir, "link-to-key"))
      File.ln_s!(Path.dirname(secret), Path.join(dir, "link-to-dir"))
      other = Path.join(Paths.get(:files), Ecto.UUID.generate())
      write!(other, "theirs.txt", "another task's")
      on_exit(fn -> File.rm_rf!(other) end)

      named = [
        secret,
        "../elsewhere/key",
        "link-to-key",
        "link-to-dir/key",
        Path.join(other, "theirs.txt"),
        Files.url(task.id, "../" <> Path.basename(other) <> "/theirs.txt"),
        ".",
        "/etc/hostname"
      ]

      artefacts = complete(task, named)

      # The address that climbs out of the files area is only an address.
      assert Enum.map(artefacts, & &1.kind) == ~w(note note note note note link note note)
      assert Enum.all?(artefacts, &(&1.vault_path == nil))
      assert File.ls(Vault.dir(:artefacts)) == {:ok, []}
    end

    test "leaves out entries that name nothing", %{task: task} do
      assert complete(task, ["", "  ", 7, %{summary: "no path"}, nil]) == []
    end

    test "says in the task's log what was stored, after the summary", %{task: task, dir: dir} do
      write!(dir, "report.md", "x")
      [artefact] = complete(task, ["report.md"])

      types = task.id |> Sessions.list_events() |> Enum.map(& &1.type)
      stored = Enum.find_index(types, &(&1 == "artefacts_stored"))
      assert stored > Enum.find_index(types, &(&1 == "task_completed"))

      event = Enum.at(Sessions.list_events(task.id), stored)

      assert [%{"id" => id, "kind" => "file", "path" => "report.md", "vault_path" => vault_path}] =
               event.payload["artefacts"]

      assert id == artefact.id
      assert vault_path == artefact.vault_path
    end

    test "a task with no artefacts stores nothing and logs nothing of it", %{task: task} do
      assert complete(task, []) == []
      refute "artefacts_stored" in (task.id |> Sessions.list_events() |> Enum.map(& &1.type))
    end

    test "a repeated call stores nothing more", %{task: task, dir: dir} do
      write!(dir, "report.md", "x")

      assert [_one] = complete(task, ["report.md"])
      assert [_one] = complete(task, ["report.md"])
    end

    test "a task with no workspace hands over from the place it started in",
         %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "b", workspace: %{type: "none"}})

      write!(Joseph.Harness.context(task).cwd, "summary.txt", "sent three emails")

      assert [%Artefact{kind: "file"} = artefact] = complete(task, ["summary.txt"])
      assert File.read!(Artefacts.location(artefact)) == "sent three emails"
    end
  end

  describe "list_artefacts" do
    setup %{coordinator: coordinator, task: task, dir: dir} do
      write!(dir, "report.md", "x")
      {:ok, other} = Tasks.start_task(coordinator, %{brief: "b", name: "Other"})
      write!(Workspaces.get(other.workspace_id).path, "notes.txt", "y")

      complete(task, [%{path: "report.md", summary: "What I found"}, "https://example.com"])
      complete(other, ["notes.txt"])
      %{other: other}
    end

    test "lists every task's artefacts, newest first", %{task: task, other: other} do
      assert {:ok, artefacts} = Tasks.list_artefacts(nil)

      assert Enum.map(artefacts, &{&1.session_id, &1.path}) == [
               {other.id, "notes.txt"},
               {task.id, "https://example.com"},
               {task.id, "report.md"}
             ]
    end

    test "lists one task's artefacts", %{other: other} do
      assert {:ok, [%Artefact{path: "notes.txt"}]} = Tasks.list_artefacts(other.id)
      assert {:error, :not_found} = Tasks.list_artefacts(Ecto.UUID.generate())
    end

    test "Joseph has the tool, with where each copy is",
         %{coordinator: coordinator, task: task} do
      assert {:ok, %{artefacts: [link, file]}} =
               Tools.call(coordinator, "list_artefacts", %{"task_id" => task.id})

      assert %{kind: "link", path: "https://example.com", location: nil} = link

      assert %{kind: "file", path: "report.md", summary: "What I found", task_id: task_id} = file
      assert task_id == task.id
      assert File.read!(file.location) == "x"

      assert {:ok, %{artefacts: all}} = Tools.call(coordinator, "list_artefacts", %{})
      assert length(all) == 3
    end

    test "a worker does not have the tool, and gives artefacts through complete_task",
         %{coordinator: coordinator} do
      {:ok, worker} = Tasks.start_task(coordinator, %{brief: "c"})
      write!(Workspaces.get(worker.workspace_id).path, "out.txt", "z")

      assert Tools.call(worker, "list_artefacts", %{}) == :unknown_tool

      assert {:ok, _} =
               Tools.call(worker, "complete_task", %{
                 "outcome" => "done",
                 "artefacts" => [
                   "out.txt",
                   %{"path" => "https://example.com/pr", "summary" => "PR"}
                 ]
               })

      assert {:ok, [%Artefact{kind: "link", summary: "PR"}, %Artefact{kind: "file"}]} =
               Tasks.list_artefacts(worker.id)
    end
  end
end
