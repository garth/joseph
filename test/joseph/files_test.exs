defmodule Joseph.FilesTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Files
  alias Joseph.Harness

  setup do
    session = create_session(%{harness: "claude-code"})
    on_exit(fn -> Files.remove(session.id) end)
    %{session: session, dir: Files.dir(session.id)}
  end

  test "an agent is told where its files area is and what its address is", %{
    session: session,
    dir: dir
  } do
    context = Harness.context(session)

    assert context.env["JOSEPH_FILES_DIR"] == dir
    assert context.env["JOSEPH_FILES_URL"] == JosephWeb.Endpoint.url() <> "/files/" <> session.id
    assert Path.dirname(dir) == Joseph.Paths.get(:files)
    assert context.instructions =~ dir

    assert context.instructions =~
             JosephWeb.Endpoint.url() <> "/files/" <> session.id <> "/preview.html"
  end

  test "the coordinator has no files area" do
    coordinator = create_session(%{kind: "coordinator", harness: "claude-code"})
    refute Map.has_key?(Harness.context(coordinator).env, "JOSEPH_FILES_DIR")
  end

  test "lists the files, with those in folders", %{session: session, dir: dir} do
    assert Files.list(session.id) == []

    File.write!(Path.join(dir, "report.html"), "<h1>Done</h1>")
    File.mkdir_p!(Path.join(dir, "shots"))
    File.write!(Path.join(dir, "shots/before.png"), "png")

    assert [%{path: "report.html", size: 13}, %{path: "shots/before.png", size: 3}] =
             Files.list(session.id)

    assert Files.url(session.id, "shots/a b.png") =~ "/files/#{session.id}/shots/a%20b.png"
  end

  test "resolves only a real file inside the folder", %{session: session, dir: dir} do
    File.write!(Path.join(dir, "ok.txt"), "x")
    File.mkdir_p!(Path.join(dir, "sub"))
    File.write!(Path.join(dir, "sub/ok.txt"), "x")

    assert {:ok, path} = Files.resolve(session.id, ["ok.txt"])
    assert path == Path.join(dir, "ok.txt")
    assert {:ok, _} = Files.resolve(session.id, ["sub", "ok.txt"])

    assert :error = Files.resolve(session.id, ["missing.txt"])
    assert :error = Files.resolve(session.id, ["sub"])
    assert :error = Files.resolve(session.id, [])
    assert :error = Files.resolve(session.id, ["..", session.id, "ok.txt"])
    assert :error = Files.resolve(session.id, ["sub", "..", "ok.txt"])
    assert :error = Files.resolve("not-a-session", ["ok.txt"])
    assert :error = Files.resolve("..", ["ok.txt"])
  end

  test "a link is neither listed nor served", %{session: session, dir: dir} do
    secret = Path.join(System.tmp_dir!(), "joseph-secret-#{System.unique_integer([:positive])}")
    File.mkdir_p!(secret)
    File.write!(Path.join(secret, "key"), "private")
    on_exit(fn -> File.rm_rf!(secret) end)

    File.ln_s!(Path.join(secret, "key"), Path.join(dir, "key"))
    File.ln_s!(secret, Path.join(dir, "folder"))

    assert Files.list(session.id) == []
    assert :error = Files.resolve(session.id, ["key"])
    assert :error = Files.resolve(session.id, ["folder", "key"])
  end

  test "the files outlive the session, until they are deleted", %{dir: _dir} do
    coordinator = running_session(%{kind: "coordinator"})
    {:ok, task} = Joseph.Tasks.start_task(coordinator, %{brief: "a"})
    dir = Files.dir(task.id)
    File.write!(Path.join(dir, "out.txt"), "x")

    {:ok, _} = Joseph.Tasks.complete_task(task, %{outcome: "done"})
    assert File.exists?(Path.join(dir, "out.txt"))

    {:ok, _} = Joseph.Tasks.archive_task(coordinator, task.id)
    assert [%{path: "out.txt"}] = Files.list(task.id)
    assert {:ok, _} = Files.resolve(task.id, ["out.txt"])

    assert :ok = Files.remove(task.id)
    refute File.exists?(dir)
    assert Files.list(task.id) == []
  end
end
