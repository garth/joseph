defmodule JosephWeb.MemoryLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import JosephWeb.OverlayHelpers, only: [text: 3, push_to: 4]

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
    root = Path.join(System.tmp_dir!(), "joseph-memlive-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders,
      coordinator: Path.join(root, "coordinator"),
      repos: Path.join(root, "repos")
    )

    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)

      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    :ok
  end

  test "lists Joseph's memories by type and each repository", %{conn: conn} do
    {:ok, _} = Memory.write(:joseph, "british-english.md", @memory)
    {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- [British](british-english.md) — spelling\n")

    {:ok, view, _html} = live(conn, ~p"/memory")

    assert has_element?(view, "#memory-type-feedback #memory-entry-british-english-md")
    assert has_element?(view, "#memory-index", "One line")
    assert has_element?(view, "#scope-joseph[aria-current=page]")
    assert has_element?(view, "#scope-repo-app")
    refute has_element?(view, "#memory-file")

    view |> element("#scope-repo-app") |> render_click()
    assert has_element?(view, "#memory-empty", "app")
  end

  test "shows, edits and deletes a memory", %{conn: conn} do
    {:ok, _} = Memory.write(:joseph, "british-english.md", @memory)
    {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- [British](british-english.md) — spelling\n")

    {:ok, view, _html} = live(conn, ~p"/memory?scope=joseph&file=british-english.md")
    assert has_element?(view, "#memory-content", "Write everything in British English.")

    view |> element("#memory-edit") |> render_click()
    assert has_element?(view, "#memory-edit-form")

    # A broken edit is refused and the text stays in the box.
    view
    |> form("#memory-edit-form", memory: %{content: "no front matter"})
    |> render_submit()

    assert has_element?(view, "#memory-edit-content", "no front matter")
    {:ok, kept} = Memory.read(:joseph, "british-english.md")
    assert kept =~ "Write everything"

    edited = String.replace(@memory, "Write everything", "Write all text")

    view
    |> form("#memory-edit-form", memory: %{content: edited})
    |> render_submit()

    assert has_element?(view, "#memory-content", "Write all text")
    {:ok, saved} = Memory.read(:joseph, "british-english.md")
    assert saved =~ "Write all text"
    assert saved =~ "modified:"

    view |> element("#memory-delete") |> render_click()
    assert Memory.files(:joseph) == []
    assert Memory.index(:joseph) == ""
    refute has_element?(view, "#memory-file")
  end

  test "says when memory is off, and Settings turns it on and off", %{conn: conn} do
    {:ok, settings, _html} = live(conn, ~p"/?settings=1")
    render(settings)
    assert text(settings, "settings", "#memory-state") == "Memory is on."

    push_to(settings, "#settings-menu", "memory_toggle", %{})
    refute Memory.enabled?()
    assert text(settings, "settings", "#memory-state") == "Memory is off."

    {:ok, view, _html} = live(conn, ~p"/memory")
    assert has_element?(view, "#memory-off")

    push_to(settings, "#settings-menu", "memory_toggle", %{})
    assert Memory.enabled?()
  end
end
