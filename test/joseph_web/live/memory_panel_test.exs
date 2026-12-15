defmodule JosephWeb.MemoryPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import JosephWeb.OverlayHelpers

  alias Joseph.Memory

  @memory """
  ---
  name: british-english
  description: Write in British English
  type: feedback
  source: user
  ---

  Write everything in British English.
  """

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-mempanel-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders,
      coordinator: Path.join(root, "coordinator"),
      repos: Path.join(root, "repos")
    )

    Application.put_env(:joseph, :claude_config_dir, Path.join(root, "claude"))
    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :claude_config_dir)

      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    {:ok, _} = Memory.write(:joseph, "british-english.md", @memory)
    {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- [British](british-english.md) — spelling\n")
    :ok
  end

  defp toggle(view) do
    view |> element("#memories-toggle") |> render_click()
    view
  end

  test "the header's button opens and closes it on every page, the Memory page too", %{
    conn: conn
  } do
    for path <- [~p"/", ~p"/schedules", ~p"/memory"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               ~s(#memories-toggle[aria-expanded="false"][aria-haspopup="dialog"][aria-label="Memory"])
             )

      refute found?(view, "memories", "#memories-panel")
      toggle(view)
      assert has_element?(view, ~s(#memories-toggle[aria-expanded="true"]))

      assert found?(
               view,
               "memories",
               ~s(#memories-scrim.widgets-scrim + #memories-panel.widgets-panel.overlay-panel.memories-panel[role="dialog"][aria-labelledby="memories-title"][phx-hook="OverlayPanel"] > #memories-head + #memories-body)
             )

      toggle(view)
      refute found?(view, "memories", "#memories-panel")
    end
  end

  test "sits after the schedules button, hidden on a phone", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#schedules-menu + #memories-menu #memories-toggle")
    refute has_element?(view, "#nav-memory")
  end

  test "Esc and the close button close it, and memory=1 opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?memory=1&memory_scope=repo:app")
    render(view)
    assert found?(view, "memories", "#memories-panel")
    assert found?(view, "memories", ~s(#memories-scope-repo-app[aria-pressed="true"]))

    view |> element("#memories-menu") |> render_keydown(%{"key" => "Escape"})
    refute found?(view, "memories", "#memories-panel")

    toggle(view)
    assert found?(view, "memories", ~s(#memories-close[aria-label="Close memory"]))
    push_to(view, "#memories-menu", "close")
    refute found?(view, "memories", "#memories-panel")
  end

  test "the phone's menu opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    html = view |> element("button#menu-memory[aria-haspopup='dialog']") |> render()
    assert html =~ "&quot;event&quot;:&quot;open&quot;"
    assert html =~ "#memories-menu"
  end

  test "lists Joseph's memories by type, each leading to the Memory page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert text(view, "memories", "#memories-summary") == "1 memory of Joseph's own"
    assert text(view, "memories", "#memories-type-feedback-title") == "How you want things done"

    entry = "#memories-type-feedback #memories-entry-british-english-md"
    assert text(view, "memories", entry) =~ "british-english"
    assert text(view, "memories", entry) =~ "Write in British English"
    assert text(view, "memories", entry) =~ "user"

    assert found?(
             view,
             "memories",
             ~s(a#memories-entry-british-english-md-link[href="/memory?scope=joseph&file=british-english.md"][data-phx-link="redirect"])
           )

    assert text(view, "memories", "#memories-index") =~ "one line"

    assert found?(
             view,
             "memories",
             ~s(a#memories-index-open[href="/memory?scope=joseph&file=MEMORY.md"])
           )

    assert found?(view, "memories", ~s(a#memories-page[href="/memory"]))
  end

  test "switches between Joseph's memory and each repository's", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "memories", ~s(#memories-scope-joseph[aria-pressed="true"]))
    assert found?(view, "memories", ~s(#memories-scope-repo-app[aria-pressed="false"]))

    push_to(view, "#memories-menu", "scope", %{"scope" => "repo:app"})
    assert text(view, "memories", "#memories-empty") =~ "nothing about app"
    assert text(view, "memories", "#memories-summary") == "0 memories about app"
    assert found?(view, "memories", ~s(a#memories-page[href="/memory?scope=repo%3Aapp"]))

    # One it does not know is Joseph's.
    push_to(view, "#memories-menu", "scope", %{"scope" => "repo:nope"})
    assert found?(view, "memories", ~s(#memories-scope-joseph[aria-pressed="true"]))
  end

  test "says when memory is off", %{conn: conn} do
    Memory.put_enabled(false)
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "memories", "#memories-off")
  end
end
