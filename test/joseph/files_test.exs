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

  test "Joseph has no files area" do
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

  test "opens only a real file inside the folder", %{session: session, dir: dir} do
    File.write!(Path.join(dir, "ok.txt"), "x")
    File.mkdir_p!(Path.join(dir, "sub"))
    File.write!(Path.join(dir, "sub/ok.txt"), "y")

    assert {:ok, "x"} = read(session.id, ["ok.txt"])
    assert {:ok, "y"} = read(session.id, ["sub", "ok.txt"])
    assert {:ok, %{name: "ok.txt", size: 1} = file} = Files.open(session.id, ["ok.txt"])
    Files.close(file)

    assert :error = Files.open(session.id, ["missing.txt"])
    assert :error = Files.open(session.id, ["sub"])
    assert :error = Files.open(session.id, [])
    assert :error = Files.open(session.id, ["..", session.id, "ok.txt"])
    assert :error = Files.open(session.id, ["sub", "..", "ok.txt"])
    assert :error = Files.open("not-a-session", ["ok.txt"])
    assert :error = Files.open("..", ["ok.txt"])
  end

  test "a session ID is taken only as the server writes one", %{session: session, dir: dir} do
    File.write!(Path.join(dir, "ok.txt"), "x")

    assert {:ok, id} = Files.session_id(session.id)
    assert id == session.id
    assert :error = Files.session_id(String.upcase(session.id))
    assert :error = Files.session_id(String.replace(session.id, "-", ""))
    assert :error = Files.session_id("{" <> session.id <> "}")
    assert :error = Files.open(String.upcase(session.id), ["ok.txt"])

    # Ecto.UUID.cast/1 takes any 16 bytes, and these 16 climb out of the
    # files location.
    escape = "../joseph-escape"
    assert byte_size(escape) == 16
    assert {:ok, _} = Ecto.UUID.cast(escape)
    outside = Path.join(Path.dirname(Joseph.Paths.get(:files)), "joseph-escape")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "private")
    on_exit(fn -> File.rm_rf!(outside) end)

    assert :error = Files.session_id(escape)
    assert :error = Files.open(escape, ["secret.txt"])
    assert Files.list(escape) == []
  end

  test "a link is neither listed nor served", %{session: session, dir: dir} do
    secret = outside_folder()
    File.ln_s!(Path.join(secret, "key"), Path.join(dir, "key"))
    File.ln_s!(secret, Path.join(dir, "folder"))

    assert Files.list(session.id) == []
    assert :error = Files.open(session.id, ["key"])
    assert :error = Files.open(session.id, ["folder", "key"])
  end

  test "a hard link is neither listed nor served", %{session: session, dir: dir} do
    # Beside the files location, so on the same file system.
    secret =
      Path.join(
        Path.dirname(Joseph.Paths.get(:files)),
        "joseph-hard-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(secret)
    File.write!(Path.join(secret, "key"), "private")
    on_exit(fn -> File.rm_rf!(secret) end)

    File.ln!(Path.join(secret, "key"), Path.join(dir, "notes.md"))
    assert {:ok, %File.Stat{type: :regular, links: 2}} = File.lstat(Path.join(dir, "notes.md"))

    assert Files.list(session.id) == []
    assert :error = Files.open(session.id, ["notes.md"])

    # Two names inside the folder are refused as well.
    File.write!(Path.join(dir, "a.txt"), "a")
    File.ln!(Path.join(dir, "a.txt"), Path.join(dir, "b.txt"))
    assert :error = Files.open(session.id, ["a.txt"])

    # A hard link made after the file was looked at is caught on the open file.
    File.write!(Path.join(dir, "c.txt"), "c")

    link = fn path, modes ->
      File.ln!(path, Path.join(secret, "c-elsewhere"))
      :file.open(path, modes)
    end

    assert :error = Files.open(session.id, ["c.txt"], open: link)
  end

  test "a session folder that is a link is neither listed nor served", %{dir: dir} do
    secret = outside_folder()
    File.rm_rf!(dir)
    File.ln_s!(secret, dir)
    id = Path.basename(dir)

    assert Files.list(id) == []
    assert :error = Files.open(id, ["key"])
  end

  test "a folder swapped for a link after the check is caught on the open file", %{
    session: session,
    dir: dir
  } do
    secret = outside_folder()
    File.mkdir_p!(Path.join(dir, "sub"))
    File.write!(Path.join(dir, "sub/key"), "harmless")

    swap = fn path, modes ->
      File.rename!(Path.join(dir, "sub"), Path.join(dir, "sub-real"))
      File.ln_s!(secret, Path.join(dir, "sub"))
      :file.open(path, modes)
    end

    # The swap lands between the look at each name and the open, and the
    # open follows the link out.
    assert :error = Files.open(session.id, ["sub", "key"], open: swap)
  end

  test "a file swapped for a link after the check is caught on the open file", %{
    session: session,
    dir: dir
  } do
    secret = outside_folder()
    File.write!(Path.join(dir, "key"), "harmless")

    swap = fn path, modes ->
      File.rm!(Path.join(dir, "key"))
      File.ln_s!(Path.join(secret, "key"), Path.join(dir, "key"))
      :file.open(path, modes)
    end

    assert :error = Files.open(session.id, ["key"], open: swap)

    # Even a link to another file of the same folder.
    File.rm!(Path.join(dir, "key"))
    File.write!(Path.join(dir, "key"), "harmless")
    File.write!(Path.join(dir, "other"), "other")

    swap_inside = fn path, modes ->
      File.rm!(Path.join(dir, "key"))
      File.ln_s!("other", Path.join(dir, "key"))
      :file.open(path, modes)
    end

    assert :error = Files.open(session.id, ["key"], open: swap_inside)
  end

  test "with no /proc, a swap is caught by looking at the path again", %{
    session: session,
    dir: dir
  } do
    key = {Joseph.VerifiedFile, :proc_fd}
    previous = :persistent_term.get(key, nil)
    :persistent_term.put(key, false)

    on_exit(fn ->
      if previous == nil,
        do: :persistent_term.erase(key),
        else: :persistent_term.put(key, previous)
    end)

    secret = outside_folder()
    File.mkdir_p!(Path.join(dir, "sub"))
    File.write!(Path.join(dir, "sub/key"), "harmless")
    assert {:ok, "harmless"} = read(session.id, ["sub", "key"])

    swap = fn path, modes ->
      File.rename!(Path.join(dir, "sub"), Path.join(dir, "sub-real"))
      File.ln_s!(secret, Path.join(dir, "sub"))
      :file.open(path, modes)
    end

    assert :error = Files.open(session.id, ["sub", "key"], open: swap)

    File.write!(Path.join(dir, "key"), "harmless")

    replace = fn path, modes ->
      File.write!(Path.join(dir, "new"), "new")
      File.rename!(Path.join(dir, "new"), Path.join(dir, "key"))
      :file.open(path, modes)
    end

    assert :error = Files.open(session.id, ["key"], open: replace)
  end

  test "what is read comes from the file opened, never the path again", %{
    session: session,
    dir: dir
  } do
    File.write!(Path.join(dir, "notes.md"), "checked")
    {:ok, file} = Files.open(session.id, ["notes.md"])

    File.write!(Path.join(dir, "replacement"), "swapped in")
    File.rename!(Path.join(dir, "replacement"), Path.join(dir, "notes.md"))

    assert {:ok, "checked"} = Files.read(file, 100)
    assert {:ok, "check"} = Files.pread(file, 0, 5)
    Files.close(file)
  end

  test "a file that grows after it was opened is never read past the limit", %{
    session: session,
    dir: dir
  } do
    path = Path.join(dir, "notes.md")
    File.write!(path, String.duplicate("a", 50))
    {:ok, file} = Files.open(session.id, ["notes.md"])
    assert file.size == 50

    File.write!(path, String.duplicate("b", 10_000), [:append])

    assert {:error, :too_large} = Files.read(file, 100)
    Files.close(file)

    {:ok, file} = Files.open(session.id, ["notes.md"])
    assert {:ok, text} = Files.read(file, 10_050)
    assert byte_size(text) == 10_050
    Files.close(file)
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
    assert {:ok, "x"} = read(task.id, ["out.txt"])

    assert :ok = Files.remove(task.id)
    refute File.exists?(dir)
    assert Files.list(task.id) == []
  end

  defp read(session_id, segments) do
    with {:ok, file} <- Files.open(session_id, segments) do
      try do
        Files.read(file, 1_000_000)
      after
        Files.close(file)
      end
    end
  end

  # A folder outside the files area, with a file `key` in it.
  defp outside_folder do
    secret = Path.join(System.tmp_dir!(), "joseph-secret-#{System.unique_integer([:positive])}")
    File.mkdir_p!(secret)
    File.write!(Path.join(secret, "key"), "private")
    on_exit(fn -> File.rm_rf!(secret) end)
    secret
  end
end
