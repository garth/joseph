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

  describe "a look for a favicon that a change overtakes" do
    test "never puts a favicon over an icon chosen meanwhile", %{app: app} do
      choose = fn -> {:ok, _} = Icons.set("repo", "app", png(24, 24), "test") end

      assert {:ok, :kept} = Icons.detect("repo", "app", app, after_find: choose)
      assert %Icon{source: "chosen", type: "image/png"} = Icons.get("repo", "app")

      # Nor does a forced look that began before the choice.
      choose_again = fn -> {:ok, _} = Icons.set("repo", "app", png(30, 30), "test") end

      assert {:ok, :kept} =
               Icons.detect("repo", "app", app, force: true, after_find: choose_again)

      assert %Icon{source: "chosen", width: 30} = Icons.get("repo", "app")
    end

    test "never puts a favicon back over a clear made meanwhile", %{app: app} do
      clear = fn -> {:ok, _} = Icons.clear("repo", "app") end

      assert {:ok, :kept} = Icons.detect("repo", "app", app, after_find: clear)
      assert %Icon{source: "cleared"} = Icons.row("repo", "app")

      {:ok, _} = Icons.detect("repo", "app", app, force: true)
      assert {:ok, :kept} = Icons.detect("repo", "app", app, force: true, after_find: clear)
      assert Icons.get("repo", "app") == nil
    end

    test "writes and broadcasts when nothing changed meanwhile", %{app: app} do
      Icons.subscribe()
      assert {:ok, %Icon{source: "detected"}} = Icons.detect("repo", "app", app)
      assert_received {:workspace_icon, "repo", "app"}

      {:ok, _} = Icons.set("repo", "app", png(24, 24), "test")
      assert_received {:workspace_icon, "repo", "app"}

      assert {:ok, %Icon{source: "detected"}} = Icons.detect("repo", "app", app, force: true)
      assert_received {:workspace_icon, "repo", "app"}

      assert {:ok, :kept} = Icons.detect("repo", "app", app, after_find: fn -> :ok end)
      refute_received {:workspace_icon, _, _}
    end
  end

  describe "where an icon is read from" do
    test "an attachment whose folder became a link is refused", %{joseph: joseph} do
      attachment = attach(joseph.id, "logo.png", png(40, 40))
      folder = Path.join(Joseph.Attachments.root(), attachment.id)
      elsewhere = folder <> "-elsewhere"
      File.rename!(folder, elsewhere)
      File.ln_s!(elsewhere, folder)

      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "attachment" => attachment.id
               })

      assert message =~ "cannot be read"
      assert Icons.row("repo", "plain") == nil
    end

    test "another conversation's attachment and a removed one are refused",
         %{joseph: joseph, worker: worker} do
      theirs = attach(worker.id, "logo.png", png(40, 40))

      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "attachment" => theirs.id
               })

      assert message =~ "is not the id of a file the user attached"

      gone = attach(joseph.id, "old.png", png(40, 40))
      File.rm_rf!(Path.join(Joseph.Attachments.root(), gone.id))

      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "plain",
                 "attachment" => gone.id
               })

      assert message =~ "old.png is no longer on the server"
      assert Icons.row("repo", "plain") == nil
    end

    test "a named workspace whose folder became a link is not looked in" do
      {:ok, workspace} = Workspaces.create(%{type: "named", name: "linked"}, [])
      elsewhere = workspace.path <> "-elsewhere"
      on_exit(fn -> File.rm_rf!(elsewhere) end)
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, "favicon.png"), png(32, 32))
      File.rm_rf!(workspace.path)
      File.ln_s!(elsewhere, workspace.path)

      assert {:error, :not_found} = Icons.detect("named", "linked", workspace.path)
      assert Icons.backfill() |> Enum.member?({"named", "linked"}) == false
    end
  end

  describe "naming the project" do
    setup %{app: app} do
      {:ok, workspace} = Workspaces.create(%{type: "named", name: "app"}, [])
      File.write!(Path.join(workspace.path, "favicon.png"), png(32, 32))
      %{named: workspace, repo: app}
    end

    test "a name that is both a repository and a named workspace needs its kind",
         %{joseph: joseph} do
      assert {:error, message} =
               Tools.call(joseph, "set_workspace_icon", %{"workspace" => "app", "detect" => true})

      assert message =~ "both a repository and a named workspace"

      assert {:ok, %{kind: "named", icon: %{type: "image/png"}}} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "app",
                 "kind" => "named",
                 "detect" => true
               })

      assert {:ok, %{kind: "repo", icon: %{type: "image/svg+xml"}}} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "app",
                 "kind" => "repo",
                 "detect" => true
               })

      assert {:ok, %{kind: "named", icon: nil}} =
               Tools.call(joseph, "clear_workspace_icon", %{
                 "workspace" => "app",
                 "kind" => "named"
               })

      assert Icons.get("named", "app") == nil
      assert %Icon{} = Icons.get("repo", "app")

      assert {:error, "kind must be repo or named"} =
               Tools.call(joseph, "set_workspace_icon", %{
                 "workspace" => "app",
                 "kind" => "other",
                 "detect" => true
               })
    end
  end

  describe "looking later" do
    setup do
      on_exit(fn ->
        Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: false)
      end)
    end

    test "detect_later/2 looks in a process of its own by default" do
      {:ok, workspace} = Workspaces.create(%{type: "named", name: "later"}, [])
      File.write!(Path.join(workspace.path, "favicon.png"), png(32, 32))

      Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: :async)
      Icons.subscribe()
      assert :ok = Icons.detect_later("named", "later")
      assert_receive {:workspace_icon, "named", "later"}, 5_000
      assert %Icon{source: "detected"} = Icons.get("named", "later")
    end

    test "a scratch area kept as a named workspace gets its favicon" do
      Application.put_env(:joseph, :workspace_icons, backfill: nil, detect: :inline)
      {:ok, scratch} = Workspaces.create(%{type: "scratch"}, [])
      File.write!(Path.join(scratch.path, "favicon.png"), png(32, 32))

      assert {:ok, %Workspaces.Workspace{type: "named"}} = Workspaces.promote(scratch, "kept")
      assert %Icon{type: "image/png", origin: "favicon.png"} = Icons.get("named", "kept")
    end

    test "the backfill process looks, then looks again after its interval" do
      alias Joseph.Workspaces.IconBackfill

      assert {:ok, 0} = IconBackfill.init(0)
      assert {:noreply, 0} = IconBackfill.handle_info(:backfill, 0)
      assert %Icon{source: "detected"} = Icons.get("repo", "app")
      assert_receive :backfill, 1_000
    end
  end

  describe "a favicon the check fails on or takes too long over" do
    setup %{app: app} do
      settings = Application.get_env(:joseph, :workspace_icons)
      on_exit(fn -> Application.put_env(:joseph, :workspace_icons, settings) end)
      File.write!(Path.join(app, "static/favicon.png"), png(32, 32))
      :ok
    end

    test "is passed over for the next one within the time allowed", %{app: app} do
      Application.put_env(:joseph, :workspace_icons, detect: false, check_timeout: 100)

      slow =
        ~s(<svg xmlns="http://www.w3.org/2000/svg" ) <>
          Enum.map_join(1..30_000, " ", &~s(data-a#{&1}="")) <> "/>"

      File.write!(Path.join(app, "static/favicon.svg"), slow)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {micros, found} = :timer.tc(fn -> Joseph.Workspaces.IconFinder.find(app) end)
          assert {:ok, %{type: "image/png", origin: "static/favicon.png"}} = found
          assert micros < 1_500_000
        end)

      # The log says which file was passed over, by its size, and why.
      assert log =~ "The check of an icon of #{byte_size(slow)} bytes was stopped after 100 ms"

      # A picture set by hand has the same limit, and is refused.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {micros, set} = :timer.tc(fn -> Icons.set("repo", "plain", slow, "test") end)
          assert {:error, {:invalid_icon, text}} = set
          assert text =~ "could not be checked in the time allowed"
          assert micros < 1_500_000
        end)

      assert log =~ "was stopped after 100 ms"
      assert Icons.get("repo", "plain") == nil
    end

    test "an SVG with a huge size is kept, with no size", %{app: app} do
      svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1e100 1e100"/>)
      File.write!(Path.join(app, "static/favicon.svg"), svg)

      assert {:ok, %Icon{type: "image/svg+xml", width: nil, height: nil}} =
               Icons.detect("repo", "app", app, force: true)

      assert {:ok, %Icon{width: nil}} = Icons.set("repo", "plain", svg, "test")
    end
  end
end
