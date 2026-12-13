defmodule JosephWeb.DocumentControllerTest do
  use JosephWeb.ConnCase

  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Files

  setup do
    session = create_session(%{harness: "claude-code", name: "writer"})
    dir = Files.dir(session.id)
    File.mkdir_p!(Path.join(dir, "plans"))

    File.write!(
      Path.join(dir, "plans/the plan.md"),
      "# The plan\n\nSee [the notes](../notes.md) and ![a chart](chart.png).\n\n<script>alert(1)</script>"
    )

    File.write!(Path.join(dir, "notes.md"), "Notes, with no heading.")
    File.write!(Path.join(dir, "report.html"), "<h1>Report</h1>")
    on_exit(fn -> Files.remove(session.id) end)
    %{session: session, dir: dir}
  end

  test "renders a task's Markdown document for the viewer", %{conn: conn, session: session} do
    conn = get(conn, "/documents/#{session.id}/plans/the%20plan.md")
    body = json_response(conn, 200)

    assert body["name"] == "the plan.md"
    assert body["title"] == "The plan"
    assert body["raw"] == "/files/#{session.id}/plans/the%20plan.md"
    assert body["download"] == "/files/#{session.id}/plans/the%20plan.md?download=1"
    assert body["size"] > 0

    assert body["html"] =~ ~s(<h1 id="md-the-plan">The plan</h1>)
    assert body["html"] =~ ~s(<a class="file-markdown" href="/files/#{session.id}/notes.md")
    assert body["html"] =~ ~s(<img src="/files/#{session.id}/plans/chart.png")
    refute body["html"] =~ "<script"

    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    notes = conn |> recycle() |> get("/documents/#{session.id}/notes.md") |> json_response(200)
    assert notes["title"] == nil
    assert notes["html"] =~ "Notes, with no heading."
  end

  test "reaches only Markdown files in the files area", %{conn: conn, session: session, dir: dir} do
    File.ln_s!(Path.join(dir, "notes.md"), Path.join(dir, "link.md"))

    for path <- [
          "report.html",
          "nope.md",
          "plans",
          "link.md",
          "..%2f..%2fjoseph_test.md",
          "plans/../../x.md",
          "plans/%2e%2e/%2e%2e/x.md"
        ] do
      assert json_response(get(conn, "/documents/#{session.id}/#{path}"), 404) == %{
               "error" => "not_found"
             },
             path
    end

    assert conn |> get("/documents/#{Ecto.UUID.generate()}/notes.md") |> json_response(404)
    assert conn |> get("/documents/not-a-session/notes.md") |> json_response(404)
    assert conn |> get("/documents/#{String.upcase(session.id)}/notes.md") |> json_response(404)
  end

  test "a session ID that climbs out of the files area is not found", %{conn: conn} do
    outside = Path.join(Path.dirname(Joseph.Paths.get(:files)), "joseph-escape")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.md"), "# Private")
    on_exit(fn -> File.rm_rf!(outside) end)

    body = conn |> get("/documents/..%2Fjoseph-escape/secret.md") |> json_response(404)
    assert body == %{"error" => "not_found"}
  end

  test "a hard link to a file elsewhere is not found", %{conn: conn, session: session, dir: dir} do
    outside = Path.join(Path.dirname(Joseph.Paths.get(:files)), "joseph-hard-doc")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret"), "# Private")
    on_exit(fn -> File.rm_rf!(outside) end)
    File.ln!(Path.join(outside, "secret"), Path.join(dir, "leak.md"))

    assert conn |> get("/documents/#{session.id}/leak.md") |> json_response(404)
    assert conn |> get("/files/#{session.id}/leak.md") |> response(404)
  end

  test "a document over the limit is offered as it is", %{conn: conn, session: session, dir: dir} do
    previous = Application.get_env(:joseph, :documents)
    Application.put_env(:joseph, :documents, max_bytes: 100)
    on_exit(fn -> Application.put_env(:joseph, :documents, previous) end)

    File.write!(Path.join(dir, "big.md"), String.duplicate("word ", 40))
    body = conn |> get("/documents/#{session.id}/big.md") |> json_response(413)

    assert body["error"] == "too_large"
    assert body["size"] == 200
    assert body["limit"] == 100
    assert body["raw"] == "/files/#{session.id}/big.md"
    assert body["download"] == "/files/#{session.id}/big.md?download=1"
    refute Map.has_key?(body, "html")
  end

  test "a document whose HTML would be too large is offered as it is", %{
    conn: conn,
    session: session,
    dir: dir
  } do
    previous = Application.get_env(:joseph, :documents)
    Application.put_env(:joseph, :documents, max_html_bytes: 50_000)
    on_exit(fn -> Application.put_env(:joseph, :documents, previous) end)

    # A few kilobytes of text that would render into megabytes.
    long = String.duplicate("x", 5_000)
    text = String.duplicate("[a][r] ", 500) <> "\n\n[r]: https://example.com/#{long}\n"
    File.write!(Path.join(dir, "refs.md"), text)

    body = conn |> get("/documents/#{session.id}/refs.md") |> json_response(413)

    assert body["error"] == "too_large"
    assert body["rendered"] == true
    assert body["raw"] == "/files/#{session.id}/refs.md"
    refute Map.has_key?(body, "html")
  end

  test "a file that is not text says so", %{conn: conn, session: session, dir: dir} do
    File.write!(Path.join(dir, "binary.md"), <<0xFF, 0xFE, 0x00, 0x01>>)
    body = conn |> get("/documents/#{session.id}/binary.md") |> json_response(422)

    assert body["error"] == "not_text"
    assert body["raw"] == "/files/#{session.id}/binary.md"

    # UTF-16 with no byte order mark is valid UTF-8, with a NUL beside
    # each letter, and so is binary with a NUL in it.
    utf16 = :unicode.characters_to_binary("# Notes\n\nSome text.", :utf8, {:utf16, :little})
    assert String.valid?(utf16)
    File.write!(Path.join(dir, "utf16.md"), utf16)
    File.write!(Path.join(dir, "nul.md"), "# Notes\n\n" <> <<0>> <> "rest")

    for name <- ["utf16.md", "nul.md"] do
      body = conn |> get("/documents/#{session.id}/#{name}") |> json_response(422)
      assert body["error"] == "not_text", name
    end
  end

  test "a fetch may ask for JSON, or for anything", %{conn: conn, session: session} do
    for accept <- ["application/json", "*/*", "text/html", "application/json, text/plain, */*"] do
      body =
        conn
        |> put_req_header("accept", accept)
        |> get("/documents/#{session.id}/notes.md")
        |> json_response(200)

      assert body["name"] == "notes.md", accept
    end
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn, session: session} do
    assert redirected_to(get(conn, "/documents/#{session.id}/notes.md")) == "/login"

    json =
      conn
      |> put_req_header("accept", "application/json")
      |> get("/documents/#{session.id}/notes.md")

    assert redirected_to(json) == "/login"
  end

  test "the session page opens a document in the viewer", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert has_element?(view, "#markdown-viewer[phx-hook=MarkdownViewer][phx-update=ignore]")
    assert has_element?(view, "#image-viewer[phx-hook=ImageViewer]")

    assert has_element?(
             view,
             ~s(#files a.file-markdown[href="/files/#{session.id}/notes.md"][aria-haspopup=dialog][target=_blank]),
             "notes.md"
           )

    assert has_element?(
             view,
             ~s(#files a.file-markdown[href="/files/#{session.id}/plans/the%20plan.md"])
           )

    # Anything else still opens in a new tab.
    assert has_element?(
             view,
             ~s|#files a[href="/files/#{session.id}/report.html"][target=_blank]:not(.file-markdown):not([aria-haspopup])|
           )
  end

  test "Joseph's message opens a task's document in the viewer", %{
    conn: conn,
    session: session
  } do
    {:ok, coordinator} = Joseph.Coordinator.ensure_started()
    address = Files.url(session.id, "notes.md")
    {:ok, _} = Joseph.Tasks.notify_user(coordinator, "The notes: [notes.md](#{address})")

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#markdown-viewer[phx-hook=MarkdownViewer][phx-update=ignore]")
    assert has_element?(view, "#markdown-viewer-dialog[aria-labelledby=markdown-viewer-title]")
    assert has_element?(view, "#markdown-viewer-close[aria-label]")
    assert has_element?(view, "#markdown-viewer-scroll[role=region][tabindex='0']")

    assert has_element?(
             view,
             ~s(#messages a.file-markdown[href="/files/#{session.id}/notes.md"][aria-haspopup=dialog]),
             "notes.md"
           )
  end
end
