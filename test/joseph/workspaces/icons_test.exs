defmodule Joseph.Workspaces.IconsTest do
  use Joseph.DataCase

  import Joseph.AttachmentFixtures, only: [attach: 3, clear_uploads_on_exit: 0]
  import Joseph.ImageFixtures
  import Joseph.SessionHelpers
  import Joseph.VaultHelpers

  alias Joseph.Files
  alias Joseph.MCP.Tools
  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Icon, Icons}

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>)

  setup :own_vault

  setup do
    stop_sessions_on_exit()
    clear_uploads_on_exit()

    root = Path.join(System.tmp_dir!(), "joseph-icons-#{System.unique_integer([:positive])}")
    app = Path.join(root, "app")
    plain = Path.join(root, "plain")
    File.mkdir_p!(Path.join(app, "static"))
    File.mkdir_p!(plain)
    File.write!(Path.join(app, "static/favicon.svg"), @svg)

    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => app, "plain" => plain})

    on_exit(fn ->
      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: joseph.id, name: "artist"})
    on_exit(fn -> Files.remove(worker.id) end)

    %{app: app, plain: plain, joseph: joseph, worker: worker}
  end

  describe "the backfill" do
    test "finds a favicon for each project with none, once", %{app: app} do
      Icons.subscribe()
      assert Icons.backfill() == [{"repo", "app"}]
      assert_received {:workspace_icon, "repo", "app"}

      assert %Icon{type: "image/svg+xml", source: "detected", origin: "static/favicon.svg"} =
               Icons.get("repo", "app")

      assert Icons.get("repo", "plain") == nil

      # A project with an icon is not looked at again; one with none is.
      File.write!(Path.join(app, "static/favicon.svg"), String.replace(@svg, "16", "20"))
      assert Icons.backfill() == []
      assert Icons.get("repo", "app").data == @svg
    end

    test "leaves a cleared icon cleared" do
      {:ok, _} = Icons.clear("repo", "app")
      assert Icons.backfill() == []
      assert Icons.get("repo", "app") == nil
      assert %Icon{source: "cleared"} = Icons.row("repo", "app")
    end

    test "covers named workspaces" do
      Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: :inline)

      on_exit(fn ->
        Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: false)
      end)

      {:ok, workspace} = Workspaces.create(%{type: "named", name: "site"}, [])
      assert Icons.get("named", "site") == nil

      File.write!(Path.join(workspace.path, "favicon.png"), png(32, 32))
      assert {"named", "site"} in Icons.backfill()
      assert Icons.url_for(workspace) =~ ~r"^/workspace-icons/named/site\?v=[0-9a-f]{16}$"
    end
  end

  test "a named workspace made with a favicon gets it at once" do
    Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: :inline)

    on_exit(fn ->
      Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: false)
    end)

    {:ok, path} = Joseph.Vault.resolve(:workspaces, "notes/site")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "icon.svg"), @svg)

    {:ok, workspace} = Workspaces.create(%{type: "named", name: "notes/site"}, [])
    assert %Icon{type: "image/svg+xml"} = Icons.get("named", "notes/site")
    assert Icons.url_for(workspace) =~ "/workspace-icons/named/notes/site?v="
  end

  test "url_for/2 gives an icon to a repository's worktrees and to nothing else" do
    Icons.backfill()
    versions = Icons.versions()

    assert Icons.url_for(%Workspaces.Workspace{type: "repo", repo: "app"}, versions) =~
             "/workspace-icons/repo/app?v="

    assert Icons.url_for(%Workspaces.Workspace{type: "repo", repo: "plain"}, versions) == nil
    assert Icons.url_for(%Workspaces.Workspace{type: "scratch"}, versions) == nil
    assert Icons.url_for(nil, versions) == nil
  end

  describe "set_workspace_icon" do
    test "takes a picture from a task's files area in place of the favicon",
         %{joseph: joseph, worker: worker} do
      Icons.backfill()
      File.write!(Path.join(Files.dir(worker.id), "logo.png"), png(64, 64))

      assert {:ok, %{workspace: "app", kind: "repo", icon: icon}} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "app",
                 "image" => "/files/#{worker.id}/logo.png"
               })

      assert %{type: "image/png", width: 64, source: "chosen"} = icon
      assert %Icon{type: "image/png", source: "chosen"} = Icons.get("repo", "app")

      # The backfill and a new look for favicons leave the choice alone.
      assert Icons.backfill() == []
      assert {:ok, :kept} = Icons.detect("repo", "app", "/nowhere")
      assert Icons.get("repo", "app").type == "image/png"
    end

    test "takes a picture the user attached", %{joseph: joseph} do
      attachment = attach(joseph.id, "logo.png", png(40, 40))

      assert {:ok, %{icon: %{type: "image/png", width: 40, from: "attachment logo.png"}}} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "attachment" => attachment.id
               })

      assert Icons.get("repo", "plain").data == png(40, 40)
    end

    test "refuses an unsafe SVG and an oversized file, and changes nothing",
         %{joseph: joseph, worker: worker} do
      dir = Files.dir(worker.id)

      File.write!(
        Path.join(dir, "bad.svg"),
        ~s|<svg xmlns="http://www.w3.org/2000/svg" onload="x()"/>|
      )

      File.write!(Path.join(dir, "huge.png"), png(10, 10) <> :binary.copy(<<0>>, 600_000))
      File.write!(Path.join(dir, "notes.txt"), "hello")

      for {file, words} <- [
            {"bad.svg", "cannot be an icon"},
            {"huge.png", "over the limit"},
            {"notes.txt", "cannot be an icon"}
          ] do
        assert {:error, message} =
                 Tools.call(joseph, "set_workspace_icon", %{
                   "workspace" => "plain",
                   "image" => "/files/#{worker.id}/#{file}"
                 })

        assert message =~ words, file
      end

      bad =
        attach(joseph.id, "bad.svg", ~s|<svg xmlns="http://www.w3.org/2000/svg"><script/></svg>|)

      assert {:error, _} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "attachment" => bad.id
               })

      assert Icons.row("repo", "plain") == nil
    end

    test "detect: true looks for the favicon again, even after a clear", %{joseph: joseph} do
      {:ok, _} = Icons.clear("repo", "app")

      assert {:ok, %{icon: %{type: "image/svg+xml", source: "detected"}}} =
               Tools.call(joseph, "set_workspace_icon", %{"workspace" => "app", "detect" => true})

      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "detect" => true
               })

      assert message =~ "no favicon was found"
    end

    test "needs one source and a project that exists", %{joseph: joseph, worker: worker} do
      assert {:error, "give one of image, attachment and detect: true"} =
               Tools.call(joseph, "set_workspace_icon", %{"workspace" => "app"})

      assert {:error, "give only one of image, attachment and detect"} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "app",
                 "image" => "/files/#{worker.id}/x.png",
                 "detect" => true
               })

      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{"workspace" => "nope", "detect" => true})

      assert message =~ "no listed repository or named workspace called nope"
    end

    test "is Joseph's only", %{worker: worker} do
      assert Tools.call(worker, "set_workspace_icon", %{"workspace" => "app", "detect" => true}) ==
               :unknown_tool
    end
  end

  test "clear_workspace_icon takes the icon away", %{joseph: joseph} do
    Icons.backfill()
    Icons.subscribe()

    assert {:ok, %{workspace: "app", icon: nil}} =
             Tools.call(joseph, "clear_workspace_icon", %{"workspace" => "app"})

    assert_received {:workspace_icon, "repo", "app"}
    assert Icons.get("repo", "app") == nil
    assert Icons.versions() == %{}
  end
end
