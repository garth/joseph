defmodule JosephWeb.EditorControllerTest do
  use JosephWeb.ConnCase

  # A refused link is logged, which these tests cause on purpose.
  @moduletag :capture_log

  alias Joseph.EditorUpstream
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces.Workspace

  setup do
    path = Path.join([Paths.get(:workspaces), "ed#{System.unique_integer([:positive])}", "w t"])
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf(Path.dirname(path)) end)

    EditorUpstream.configure("/run/joseph-editor/editor.sock")
    %{workspace: Repo.insert!(%Workspace{type: "repo", repo: "demo", branch: "b", path: path})}
  end

  test "a workspace's link goes to the editor with its folder", %{
    conn: conn,
    workspace: workspace
  } do
    conn = get(conn, ~p"/code/#{workspace.id}")

    assert redirected_to(conn) ==
             "/vscode/?folder=" <> String.replace(workspace.path, " ", "%20")
  end

  test "a listed repository's link goes to its checkout", %{conn: conn, workspace: workspace} do
    repos = Application.get_env(:joseph, :repos)
    on_exit(fn -> Application.put_env(:joseph, :repos, repos || %{}) end)
    Application.put_env(:joseph, :repos, %{"demo" => workspace.path})

    conn = get(conn, ~p"/code/repo/demo")
    assert redirected_to(conn) =~ "/vscode/?folder="

    assert conn |> get(~p"/code/repo/other") |> html_response(404) =~
             "no such workspace"
  end

  test "an unknown workspace, and a path in place of an id, open nothing", %{conn: conn} do
    for id <- [Ecto.UUID.generate(), "nope", "..%2F..%2Fetc"] do
      conn = conn |> get("/code/" <> id)
      assert html_response(conn, 404) =~ "editor-refused-message"
    end
  end

  test "a removed workspace says so", %{conn: conn, workspace: workspace} do
    Repo.update!(Ecto.Changeset.change(workspace, removed_at: DateTime.utc_now()))
    assert conn |> get(~p"/code/#{workspace.id}") |> html_response(404) =~ "has been removed"
  end

  test "a workspace whose folder became a link is refused", %{conn: conn, workspace: workspace} do
    File.rm_rf!(workspace.path)
    File.ln_s!("/etc", workspace.path)

    assert conn |> get(~p"/code/#{workspace.id}") |> html_response(404) =~ "part of its path"
  end

  test "without an editor the link says there is none", %{conn: conn, workspace: workspace} do
    EditorUpstream.configure(nil)
    assert conn |> get(~p"/code/#{workspace.id}") |> html_response(404) =~ "not set up"
  end

  @tag :logged_out
  test "a browser that is not logged in is sent to log in", %{conn: conn, workspace: workspace} do
    assert conn |> get(~p"/code/#{workspace.id}") |> redirected_to() == ~p"/login"
    assert conn |> get(~p"/code/repo/demo") |> redirected_to() == ~p"/login"
  end
end
