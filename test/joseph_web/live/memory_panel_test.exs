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

  test "the header's button opens and closes it on every page", %{conn: conn} do
    for path <- [~p"/", ~p"/schedules"] do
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

  test "lists Joseph's memories by type, each opening in the overlay", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert text(view, "memories", "#memories-summary") == "1 memory of Joseph's own"
    assert text(view, "memories", "#memories-type-feedback-title") == "How you want things done"

    entry = "#memories-type-feedback #memories-entry-british-english-md"
    assert text(view, "memories", entry) =~ "british-english"
    assert text(view, "memories", entry) =~ "Write in British English"
    assert text(view, "memories", entry) =~ "user"

    assert found?(view, "memories", ~s(button#memories-entry-british-english-md-link))
    refute found?(view, "memories", "#memories-back")
    assert text(view, "memories", "#memories-status") == ""

    assert text(view, "memories", "#memories-index") =~ "one line"
    assert text(view, "memories", "#memories-index") =~ "first 200 lines go into Joseph's"
    assert found?(view, "memories", ~s(button#memories-index-open))
    refute found?(view, "memories", "a[href^='/memory']")
  end

  test "switches between Joseph's memory and each repository's", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "memories", ~s(#memories-scope-joseph[aria-pressed="true"]))
    assert found?(view, "memories", ~s(#memories-scope-repo-app[aria-pressed="false"]))

    push_to(view, "#memories-menu", "scope", %{"scope" => "repo:app"})
    assert text(view, "memories", "#memories-empty") =~ "nothing about app"
    assert text(view, "memories", "#memories-summary") == "0 memories about app"
    assert text(view, "memories", "#memories-index") =~ "No index yet"

    # One it does not know is Joseph's.
    push_to(view, "#memories-menu", "scope", %{"scope" => "repo:nope"})
    assert found?(view, "memories", ~s(#memories-scope-joseph[aria-pressed="true"]))
  end

  describe "a memory in the detail view" do
    test "opens from its row, and Back and Esc go back to the list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})

      assert text(view, "memories", "#memories-file-name") == "british-english.md"
      assert text(view, "memories", "#memories-content") =~ "Write everything in British English."

      assert text(view, "memories", "#memories-summary") ==
               "british-english.md in Joseph's memory"

      refute found?(view, "memories", "#memories-list")
      refute found?(view, "memories", "#memories-scopes")

      assert found?(
               view,
               "memories",
               ~s(button#memories-back[aria-label="Back to the list"][phx-hook="OverlayBack"][data-return="memories-entry-british-english-md-link"])
             )

      push_to(view, "#memories-menu", "back")
      assert found?(view, "memories", "#memories-list")
      refute found?(view, "memories", "#memories-back")

      # Esc goes back a step while a memory is shown, and closes from the list.
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})
      view |> element("#memories-menu") |> render_keydown(%{"key" => "Escape"})
      assert found?(view, "memories", "#memories-list")
      view |> element("#memories-menu") |> render_keydown(%{"key" => "Escape"})
      refute found?(view, "memories", "#memories-panel")
    end

    test "a second Back sent from the same step goes no further", %{conn: conn} do
      # On a touch screen with a keyboard, Esc also presses the back button
      # through the browser's CloseWatcher, so one press sends back twice.
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})
      push_to(view, "#memories-menu", "edit")
      assert found?(view, "memories", ~s(#memories-back[aria-label="Stop editing"]))

      push_to(view, "#memories-menu", "back", %{"from" => "Stop editing"})
      push_to(view, "#memories-menu", "back", %{"from" => "Stop editing"})
      assert found?(view, "memories", "#memories-content")
      refute found?(view, "memories", "#memories-edit-form")

      push_to(view, "#memories-menu", "back", %{"from" => "Back to the list"})
      push_to(view, "#memories-menu", "back", %{"from" => "Back to the list"})
      assert found?(view, "memories", "#memories-list")
      assert found?(view, "memories", "#memories-panel")
    end

    test "the index opens too, and goes back to its link", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "MEMORY.md"})
      assert text(view, "memories", "#memories-content") =~ "[British](british-english.md)"
      assert found?(view, "memories", ~s(#memories-back[data-return="memories-index-open"]))
    end

    test "an address opens it, and a name that is not a file is ignored", %{conn: conn} do
      {:ok, view, _html} =
        live(conn, ~p"/?memory=1&memory_scope=joseph&memory_file=british-english.md")

      render(view)
      assert text(view, "memories", "#memories-file-name") == "british-english.md"

      {:ok, view, _html} = live(conn, ~p"/?memory=1&memory_file=../secret")
      render(view)
      assert found?(view, "memories", "#memories-list")

      {:ok, view, _html} = live(conn, ~p"/?memory=1&memory_file=gone.md")
      render(view)
      assert found?(view, "memories", "#memories-missing")
      refute found?(view, "memories", "#memories-edit")
    end

    test "edits it, refusing a broken file and keeping the text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})
      push_to(view, "#memories-menu", "edit")

      assert found?(view, "memories", "form#memories-edit-form textarea#memories-edit-content")
      assert found?(view, "memories", ~s(#memories-back[aria-label="Stop editing"]))
      refute found?(view, "memories", "#memories-delete")

      push_to(view, "#memories-menu", "save", %{"memory" => %{"content" => "no front matter"}})
      assert text(view, "memories", "#memories-edit-content") == "no front matter"
      assert text(view, "memories", "#memories-status") =~ "Not saved:"

      assert found?(
               view,
               "memories",
               ~s(#memories-status[role="status"][data-tone="error"])
             )

      {:ok, kept} = Memory.read(:joseph, "british-english.md")
      assert kept =~ "Write everything"

      edited =
        @memory
        |> String.replace("Write everything", "Write all text")
        |> String.replace("\n", "\r\n")

      push_to(view, "#memories-menu", "save", %{"memory" => %{"content" => edited}})
      assert text(view, "memories", "#memories-status") == "Saved british-english.md."
      assert text(view, "memories", "#memories-content") =~ "Write all text"
      refute found?(view, "memories", "#memories-edit-form")

      {:ok, saved} = Memory.read(:joseph, "british-english.md")
      assert saved =~ "Write all text"
      assert saved =~ "modified:"
      refute saved =~ "\r"
    end

    test "Back from an edit keeps what was typed as a draft", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})
      push_to(view, "#memories-menu", "edit")

      view
      |> with_target("#memories-menu")
      |> render_change("draft", %{"memory" => %{"content" => "half typed"}})

      view |> element("#memories-menu") |> render_keydown(%{"key" => "Escape"})
      refute found?(view, "memories", "#memories-edit-form")
      assert found?(view, "memories", "#memories-content")
      assert found?(view, "memories", ~s(#memories-back[aria-label="Back to the list"]))

      push_to(view, "#memories-menu", "edit")
      assert text(view, "memories", "#memories-edit-content") == "half typed"
      assert text(view, "memories", "#memories-status") == "Your unsaved changes are back."

      # Cancel drops it.
      push_to(view, "#memories-menu", "cancel")
      push_to(view, "#memories-menu", "edit")
      assert text(view, "memories", "#memories-edit-content") =~ "Write everything"
    end

    test "deletes it with its line in the index, asking first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})

      assert found?(
               view,
               "memories",
               ~s(#memories-delete[data-confirm="Delete british-english.md from Joseph's memory?"])
             )

      push_to(view, "#memories-menu", "delete")
      assert Memory.files(:joseph) == []
      assert Memory.index(:joseph) == ""
      assert text(view, "memories", "#memories-status") == "Deleted british-english.md."
      assert found?(view, "memories", "#memories-empty")
      refute found?(view, "memories", "#memories-file")
    end
  end

  describe "changes made elsewhere while it is open" do
    test "the list and the shown memory follow them", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      {:ok, _} =
        Memory.write(
          :joseph,
          "profile.md",
          String.replace(@memory, "british-english", "profile")
        )

      render(view)
      assert found?(view, "memories", "#memories-entry-profile-md")
      assert text(view, "memories", "#memories-summary") == "2 memories of Joseph's own"

      push_to(view, "#memories-menu", "show", %{"file" => "profile.md"})

      {:ok, _} =
        Memory.write(
          :joseph,
          "profile.md",
          @memory
          |> String.replace("british-english", "profile")
          |> String.replace("Write everything", "Changed")
        )

      render(view)
      assert text(view, "memories", "#memories-content") =~ "Changed in British English."

      :ok = Memory.delete(:joseph, "profile.md", unindex: true)
      render(view)
      assert found?(view, "memories", "#memories-missing")
    end

    test "an edit in progress keeps what has been typed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      push_to(view, "#memories-menu", "show", %{"file" => "british-english.md"})
      push_to(view, "#memories-menu", "edit")

      view
      |> with_target("#memories-menu")
      |> render_change("draft", %{"memory" => %{"content" => "mine"}})

      {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- changed elsewhere\n")
      render(view)
      assert text(view, "memories", "#memories-edit-content") == "mine"
    end

    test "nothing is read while it is closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- changed\n")
      render(view)
      refute found?(view, "memories", "#memories-panel")
    end
  end

  test "says when memory is off, with a way to Settings", %{conn: conn} do
    Memory.put_enabled(false)
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "memories", "#memories-off")

    html = view |> panel("memories") |> LazyHTML.query("#memories-settings") |> LazyHTML.to_html()
    assert html =~ "#settings-menu"
    assert html =~ "&quot;close&quot;"
  end

  test "Settings turns memory on and off and opens this overlay", %{conn: conn} do
    {:ok, settings, _html} = live(conn, ~p"/?settings=1")
    render(settings)
    assert text(settings, "settings", "#memory-state") == "Memory is on."

    html =
      settings |> panel("settings") |> LazyHTML.query("button#memory-page") |> LazyHTML.to_html()

    assert html =~ "#memories-menu"

    push_to(settings, "#settings-menu", "memory_toggle", %{})
    refute Memory.enabled?()
    assert text(settings, "settings", "#memory-state") == "Memory is off."

    push_to(settings, "#settings-menu", "memory_toggle", %{})
    assert Memory.enabled?()
  end

  test "/memory redirects to the overlay, keeping the scope and the file", %{conn: conn} do
    assert redirected_to(get(conn, ~p"/memory")) == "/?memory=1"

    assert redirected_to(get(conn, ~p"/memory?scope=repo:app&file=x.md")) ==
             "/?memory=1&memory_file=x.md&memory_scope=repo%3Aapp"
  end
end
