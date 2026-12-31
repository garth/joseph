defmodule Joseph.EditorTest do
  use Joseph.DataCase

  alias Joseph.Editor
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.Workspace

  setup do
    for key <- [:workspaces, :scratch], do: File.mkdir_p!(Paths.get(key))
    File.mkdir_p!(Path.join(Paths.get(:vault), "workspaces"))

    repos = Application.get_env(:joseph, :repos)
    on_exit(fn -> Application.put_env(:joseph, :repos, repos || %{}) end)
    :ok
  end

  defp unique, do: "ed#{System.unique_integer([:positive])}"

  defp dir(parts) do
    path = Path.join(parts)
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  defp row(attrs), do: Repo.insert!(struct(Workspace, attrs))

  defp worktree do
    path = dir([Paths.get(:workspaces), unique(), "worktrees", "fix-1234abcd"])
    row(type: "repo", repo: "demo", branch: "fix", path: path)
  end

  describe "link/1 and address/1" do
    test "a workspace is named by its id and a repository by its name" do
      id = Ecto.UUID.generate()
      assert Editor.link({:workspace, id}) == "/code/" <> id
      assert Editor.link(%Workspace{id: id}) == "/code/" <> id
      assert Editor.link({:repo, "my repo"}) == "/code/repo/my%20repo"
    end

    test "an overview entry gets the link of its kind, and one with neither gets none" do
      id = Ecto.UUID.generate()
      assert Editor.link_for(%{kind: :repo, repo: "demo", id: "repo-demo"}) == "/code/repo/demo"
      assert Editor.link_for(%{kind: :worktree, repo: "demo", id: "ws-" <> id}) == "/code/" <> id
      assert Editor.link_for(%{kind: :scratch, id: "other"}) == nil
    end

    test "the editor's address holds the folder with nothing left to misread" do
      assert Editor.address("/srv/a b/c+d&e=f#g") ==
               "/vscode/?folder=/srv/a%20b/c%2Bd%26e%3Df%23g"
    end
  end

  describe "resolve/1" do
    test "a worktree, a scratch area and a named workspace give their folders" do
      worktree = worktree()
      scratch = row(type: "scratch", path: dir([Paths.get(:scratch), unique()]))

      named =
        row(
          type: "named",
          vault_path: "workspaces/notes",
          path: dir([Paths.get(:vault), "workspaces", unique()])
        )

      for workspace <- [worktree, scratch, named] do
        assert Editor.resolve({:workspace, workspace.id}) == {:ok, workspace.path}
      end
    end

    test "a sandboxed task's own repository opens like any worktree" do
      path = dir([Paths.get(:workspaces), ".sandboxed", "demo", unique()])
      copy = row(type: "repo", repo: "demo", copy: true, path: path)
      assert Editor.resolve({:workspace, copy.id}) == {:ok, path}
      assert Editor.check_folder(path) == {:ok, path}
    end

    test "a workspace whose directory was removed is refused as removed" do
      workspace = worktree()
      Repo.update!(Ecto.Changeset.change(workspace, removed_at: DateTime.utc_now()))

      assert Editor.resolve({:workspace, workspace.id}) == {:error, :removed}
      assert Editor.check_folder(workspace.path) == {:error, :unknown}
    end

    test "an id nobody has, and one not written as the server writes it, are not found" do
      assert Editor.resolve({:workspace, Ecto.UUID.generate()}) == {:error, :not_found}

      for id <- ["", "nope", "../../etc", String.upcase(worktree().id), <<0::128>>] do
        assert Editor.resolve({:workspace, id}) == {:error, :not_found}
      end
    end

    test "a task with no workspace opens its private directory while that is there" do
      workspace = row(type: "none")
      assert Editor.resolve({:workspace, workspace.id}) == {:error, :not_found}

      session =
        Repo.insert!(%Session{
          kind: "worker",
          name: "t",
          status: "idle",
          workspace_id: workspace.id
        })

      private = Path.join(Paths.get(:scratch), session.id)
      assert Editor.resolve({:workspace, workspace.id}) == {:error, :not_a_directory}

      dir([private])
      assert Editor.resolve({:workspace, workspace.id}) == {:ok, private}
      assert Editor.check_folder(private) == {:ok, private}
    end

    test "a folder under the scratch location named like a session, with no such task, is unknown" do
      stray = dir([Paths.get(:scratch), Ecto.UUID.generate()])
      assert Editor.check_folder(stray) == {:error, :unknown}
    end

    test "a listed repository opens at its checkout, wherever that is" do
      inside = dir([Paths.get(:workspaces), unique(), "repo"])
      outside = dir([System.tmp_dir!(), unique(), "checkout"])
      Application.put_env(:joseph, :repos, %{"in" => inside, "out" => %{path: outside}})

      assert Editor.resolve({:repo, "in"}) == {:ok, inside}
      assert Editor.resolve({:repo, "out"}) == {:ok, outside}
      assert Editor.resolve({:repo, "nope"}) == {:error, :not_found}

      # Beside the listed checkout is not the listed checkout.
      assert Editor.check_folder(Path.dirname(outside)) == {:error, :unknown}
      assert Editor.check_folder(Path.dirname(inside)) == {:error, :unknown}
    end
  end

  describe "check_folder/1" do
    test "a folder inside a workspace is allowed" do
      workspace = worktree()
      inner = dir([workspace.path, "lib", "deep"])
      assert Editor.check_folder(inner) == {:ok, inner}
    end

    test "a path not written plainly is refused before anything is looked up" do
      workspace = worktree()
      dir([workspace.path, "lib"])

      for folder <- [
            "",
            "/",
            "relative/path",
            workspace.path <> "/",
            workspace.path <> "/lib/..",
            workspace.path <> "/./lib",
            workspace.path <> "//lib",
            workspace.path <> "/lib/../../../../../etc",
            workspace.path <> <<0>>,
            workspace.path <> "\n",
            workspace.path <> <<255>>,
            "/" <> String.duplicate("a/", 600) <> "a",
            "vscode-remote://host" <> workspace.path,
            "file://" <> workspace.path
          ] do
        assert Editor.check_folder(folder) == {:error, :invalid_path}, inspect(folder)
      end

      assert Editor.check_folder(nil) == {:error, :invalid_path}
    end

    test "a folder no workspace holds is unknown, the locations themselves included" do
      workspace = worktree()

      for folder <- [
            "/etc",
            System.user_home!(),
            Paths.get(:workspaces),
            Paths.get(:scratch),
            Paths.get(:vault),
            Path.dirname(workspace.path),
            Path.dirname(Path.dirname(workspace.path)),
            workspace.path <> "-other",
            dir([Paths.get(:workspaces), unique(), "worktrees", "stray"])
          ] do
        assert Editor.check_folder(folder) == {:error, :unknown}, folder
      end
    end

    test "a row whose directory is outside every location is refused" do
      outside = dir([System.tmp_dir!(), unique()])
      workspace = row(type: "scratch", path: outside)

      assert Editor.check_folder(outside) == {:error, :outside}
      assert Editor.resolve({:workspace, workspace.id}) == {:error, :outside}

      # /etc as a workspace, by a row that should never exist.
      row(type: "named", path: "/etc")
      assert Editor.check_folder("/etc") == {:error, :outside}
    end

    test "a workspace whose directory is a link is refused" do
      target = dir([System.tmp_dir!(), unique()])
      parent = dir([Paths.get(:workspaces), unique(), "worktrees"])
      path = Path.join(parent, "linked")
      File.ln_s!(target, path)
      workspace = row(type: "repo", repo: "demo", branch: "b", path: path)

      assert Editor.resolve({:workspace, workspace.id}) == {:error, :not_a_directory}
    end

    test "a link above a workspace, inside its location, is refused" do
      real = dir([System.tmp_dir!(), unique(), "worktrees", "w"])
      link = Path.join(Paths.get(:workspaces), unique())
      File.ln_s!(Path.dirname(Path.dirname(real)), link)
      on_exit(fn -> File.rm(link) end)
      row(type: "repo", repo: "demo", branch: "b", path: Path.join([link, "worktrees", "w"]))

      assert Editor.check_folder(Path.join([link, "worktrees", "w"])) ==
               {:error, :not_a_directory}
    end

    test "a link inside a workspace is not a way out of it" do
      workspace = worktree()
      File.ln_s!("/etc", Path.join(workspace.path, "etc"))
      dir([workspace.path, "real"])
      File.ln_s!(Path.join(workspace.path, "real"), Path.join(workspace.path, "alias"))

      assert Editor.check_folder(Path.join(workspace.path, "etc")) == {:error, :not_a_directory}
      # Not even to a folder of the same workspace: the rule is no links.
      assert Editor.check_folder(Path.join(workspace.path, "alias")) == {:error, :not_a_directory}

      assert Editor.check_folder(Path.join(workspace.path, "etc/ssh")) ==
               {:error, :not_a_directory}
    end

    test "a file, and a folder that is not there, are refused" do
      workspace = worktree()
      File.write!(Path.join(workspace.path, "README.md"), "hello")

      assert Editor.check_folder(Path.join(workspace.path, "README.md")) ==
               {:error, :not_a_directory}

      assert Editor.check_folder(Path.join(workspace.path, "missing")) ==
               {:error, :not_a_directory}

      File.rm_rf!(workspace.path)
      assert Editor.resolve({:workspace, workspace.id}) == {:error, :not_a_directory}
    end

    test "a link below a listed repository kept elsewhere is refused" do
      checkout = dir([System.tmp_dir!(), unique(), "checkout"])
      File.ln_s!("/etc", Path.join(checkout, "etc"))
      Application.put_env(:joseph, :repos, %{"out" => checkout})

      assert Editor.check_folder(Path.join(checkout, "etc")) == {:error, :not_a_directory}
    end

    test "a listed repository kept elsewhere whose checkout is itself a link is refused" do
      real = dir([System.tmp_dir!(), unique(), "real"])
      File.mkdir_p!(Path.join(real, "lib"))
      link = Path.join(Path.dirname(real), "checkout")
      File.ln_s!(real, link)
      Application.put_env(:joseph, :repos, %{"out" => link, "real" => real})

      # The folder is there through the link, and is not opened through it.
      assert File.dir?(Path.join(link, "lib"))
      assert Editor.resolve({:repo, "out"}) == {:error, :not_a_directory}
      assert Editor.check_folder(Path.join(link, "lib")) == {:error, :not_a_directory}
      assert Editor.resolve({:repo, "real"}) == {:ok, real}

      # A link to somewhere else entirely, put where the checkout was.
      File.rm!(link)
      File.ln_s!("/etc", link)
      assert Editor.resolve({:repo, "out"}) == {:error, :not_a_directory}
    end

    test "a location itself may be a link, as the configuration names it" do
      real = dir([System.tmp_dir!(), unique(), "disk"])
      link = Path.join(Path.dirname(real), "workspaces")
      File.ln_s!(real, link)

      before = Application.fetch_env!(:joseph, :paths)
      on_exit(fn -> Application.put_env(:joseph, :paths, before) end)
      Application.put_env(:joseph, :paths, Keyword.put(before, :workspaces, link))

      path = dir([link, unique(), "w"])
      row(type: "repo", repo: "demo", branch: "b", path: path)
      assert Editor.check_folder(path) == {:ok, path}
    end
  end

  describe "socket/0" do
    test "there is no editor without a socket" do
      Joseph.EditorUpstream.configure(nil)
      refute Editor.enabled?()

      Joseph.EditorUpstream.configure("")
      refute Editor.enabled?()

      Joseph.EditorUpstream.configure("/run/joseph-editor/editor.sock")
      assert Editor.enabled?()
      assert Editor.socket() == "/run/joseph-editor/editor.sock"
    end
  end
end
