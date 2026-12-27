defmodule JosephWeb.MarkdownTest do
  use ExUnit.Case, async: true

  alias JosephWeb.Markdown

  defp html(text), do: text |> Markdown.to_html() |> Phoenix.HTML.safe_to_string()

  test "renders the Markdown an agent writes" do
    out = html("The task **finished**.\n\n- `hello.txt` was made\n- nothing else\n\n```\nhi\n```")

    assert out =~ "<strong>finished</strong>"
    assert out =~ "<li><code>hello.txt</code> was made</li>"
    assert out =~ "<pre><code>hi</code></pre>"
  end

  test "keeps line breaks, headings and tables" do
    assert html("one\ntwo") =~ "one<br>two"
    assert html("## Outcome") =~ "<h2>Outcome</h2>"
    assert html("| a | b |\n| --- | --- |\n| 1 | 2 |") =~ "<td>1</td>"
  end

  test "HTML in the text is shown as text" do
    out = html(~S|Done <script>alert(1)</script> <img src=x onerror="alert(2)"> <b>bold</b>|)

    refute out =~ "<script"
    refute out =~ "<img"
    refute out =~ "<b>"
    refute out =~ ~s(onerror=")
  end

  test "a link is kept only when it goes somewhere safe" do
    assert html("[docs](https://example.com/a?b=1&c=2)") =~
             ~s(<a href="https://example.com/a?b=1&amp;c=2" target="_blank" rel="noopener noreferrer nofollow">docs</a>)

    assert html("[mail](mailto:me@example.com)") =~ ~s(href="mailto:me@example.com")

    for target <- [
          "javascript:alert(1)",
          "JaVaScRiPt:alert(1)",
          "data:text/html,x",
          "/settings",
          " javascript:alert(1)"
        ] do
      out = html("[click](#{target})")
      refute out =~ "<a ", target
      assert out =~ "click"
    end
  end

  describe "files a task has put out" do
    @id "0b0c4f0e-6a56-4f0e-9d0c-3d1f8a1b2c3d"

    test "a picture is shown in place, by its path on this server" do
      out = html("![The new icon](http://localhost:4002/files/#{@id}/icon.png)")

      assert out =~ ~s(<img src="/files/#{@id}/icon.png" alt="The new icon" loading="lazy">)

      assert out =~
               ~s(<a class="file-image" href="/files/#{@id}/icon.png" aria-haspopup="dialog">)
    end

    test "a picture opens over the page, not in a new tab" do
      out = html("![The new icon](/files/#{@id}/icon.png)")

      refute out =~ "target="
      refute out =~ "aria-label"

      # With no description the link would have no name.
      assert html("![](/files/#{@id}/icon.png)") =~
               ~s(<a class="file-image" href="/files/#{@id}/icon.png" aria-haspopup="dialog" aria-label="Image">)
    end

    test "a page or a document opens in a new tab" do
      for name <- ["preview.html", "shots/report.pdf", "notes.txt"] do
        out = html("[Open it](/files/#{@id}/#{name})")

        assert out =~
                 ~s(<a class="file-open" href="/files/#{@id}/#{name}" target="_blank" rel="noopener">Open it</a>)
      end
    end

    test "a link to a picture opens it over the page, as a picture does" do
      for name <- ~w(desktop.png shots/phone.JPG a.jpeg b.gif c.webp d.svg e.avif) do
        out = html("[The page](http://localhost:4002/files/#{@id}/#{name})")

        # The hook takes a plain click. The target is for a click it leaves
        # alone, and for a page without the hook.
        assert out =~
                 ~s(<a class="file-view" href="/files/#{@id}/#{name}" target="_blank" rel="noopener" aria-haspopup="dialog">The page</a>)

        refute out =~ "<img"
        refute out =~ "file-open"
      end
    end

    test "a Markdown document opens in the document viewer" do
      for name <- ["notes.md", "plans/Plan.MD", "readme.markdown"] do
        out = html("[The plan](http://localhost:4002/files/#{@id}/#{name})")

        # The hook takes a plain click. The target is for a click it leaves
        # alone, and for a page without the hook.
        assert out =~
                 ~s(<a class="file-markdown" href="/files/#{@id}/#{name}" target="_blank" rel="noopener" aria-haspopup="dialog">The plan</a>)

        refute out =~ "file-open"
      end

      # A heading named after # is where the viewer opens it.
      assert html("[End](/files/#{@id}/notes.md#The-End)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/notes.md#md-the-end")

      assert Markdown.document?("a/b.md")
      refute Markdown.document?("a/b.txt")
    end

    test "audio and video still open in a new tab" do
      for name <- ["demo.mp4", "demo.webm", "note.mp3", "note.wav"] do
        assert html("[Play it](/files/#{@id}/#{name})") =~
                 ~s(<a class="file-open" href="/files/#{@id}/#{name}" target="_blank" rel="noopener">Play it</a>)
      end
    end

    test "a link to a picture anywhere else is an ordinary link" do
      for href <- [
            "https://example.com/shot.png",
            "https://example.com/files/#{@id}/shot.png",
            "http://localhost:4002/other/shot.png",
            "http://localhost:4002/files/not-a-session/shot.png"
          ] do
        out = html("[A shot](#{href})")

        assert out =~
                 ~s(<a href="#{href}" target="_blank" rel="noopener noreferrer nofollow">A shot</a>),
               href

        refute out =~ "file-view", href
        refute out =~ "aria-haspopup", href
      end
    end

    test "any other file is a download" do
      out = html("[The build](http://localhost:4002/files/#{@id}/build.zip)")

      assert out =~
               ~s(<a class="file-download" href="/files/#{@id}/build.zip?download=1" download>The build</a>)
    end

    test "a picture from anywhere else is not loaded" do
      for src <- [
            "https://evil.example/pixel.png?data=secret",
            "http://localhost:4002/other/x.png",
            "/files/not-a-session/x.png",
            "/files/#{@id}/../../x.png"
          ] do
        refute html("![see](#{src})") =~ "<img", src
      end

      assert html("![see](https://evil.example/p.png)") =~
               ~s(<a href="https://evil.example/p.png" target="_blank" rel="noopener noreferrer nofollow">see</a>)

      assert html("![see](javascript:alert(1))") =~ "see"
      refute html("![see](javascript:alert(1))") =~ "javascript"
    end

    test "a path is resolved as a browser would, however its dots are written" do
      # A browser takes %2e%2e, .%2E and %2E. for .. in a path, so a check
      # of the text as written would let these out of the files area.
      for target <- [
            "/files/#{@id}/%2e%2e/%2e%2e/settings",
            "/files/#{@id}/.%2E/%2E./dashboard/live.md",
            "/files/#{@id}/%2E%2E/%2e%2e/%2e%2e/x.png",
            "/files/#{@id}/..%5c..%5csettings.md",
            # Two backslashes in Markdown are one in the address.
            "/files/#{@id}/..\\\\..\\\\settings.md",
            "/files/#{@id}/sub/",
            "/files/#{@id}/sub/..",
            "/files/#{@id}//x.md"
          ] do
        out = html("[go](#{target}) ![pic](#{target})")
        refute out =~ "<a ", target
        refute out =~ "<img", target
      end

      # Dots that stay inside go, and what is written out is the path itself.
      assert html("[n](/files/#{@id}/plans/%2e%2e/./notes.md)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/notes.md")

      other = Ecto.UUID.generate()

      assert html("[o](/files/#{@id}/%2e%2e/#{other}/a.md)") =~
               ~s(<a class="file-markdown" href="/files/#{other}/a.md")

      assert html("[s](/files/#{@id}/résumé.md)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/r%C3%A9sum%C3%A9.md")
    end

    test "a session ID is taken only as the server writes it" do
      for id <- [String.upcase(@id), "aaaaaaaaaaaaaaaa", String.replace(@id, "-", "")] do
        out = html("[go](/files/#{id}/notes.md) ![pic](/files/#{id}/x.png)")
        refute out =~ "<a ", id
        refute out =~ "<img", id
      end
    end

    test "two dots inside a name are a name, and a lone % is a character" do
      assert html("[d](/files/#{@id}/report..draft.md)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/report..draft.md")

      assert html("[p](/files/#{@id}/100%.md)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/100%25.md")

      assert html("[p](/files/#{@id}/100%25.md)") =~
               ~s(<a class="file-markdown" href="/files/#{@id}/100%25.md")
    end

    test "a file address on another host is an ordinary link" do
      out = html("[x](https://evil.example/files/#{@id}/build.zip)")
      refute out =~ "file-download"
      assert out =~ ~s(href="https://evil.example/files/#{@id}/build.zip")
    end
  end

  test "a task list shows boxes that cannot be changed, each named by its words" do
    text = "- [x] done\n- [ ] to **do** later\n  - [ ] nested\n- [not a box]"
    out = html(text)
    prefix = "mdTask-#{:erlang.phash2(text)}"

    assert out =~
             ~s(<li class="task"><input type="checkbox" disabled checked aria-labelledby="#{prefix}-0"> <span id="#{prefix}-0">done</span></li>)

    # The words before a nested list name the box; the list is not part of
    # its name.
    assert out =~
             ~s(<li class="task"><input type="checkbox" disabled aria-labelledby="#{prefix}-1"> <span id="#{prefix}-1">to <strong>do</strong> later</span><ul>)

    assert out =~ ~s(aria-labelledby="#{prefix}-2"> <span id="#{prefix}-2">nested</span>)
    assert out =~ "<li>[not a box]</li>"

    loose = "1. [X] loose\n\n2. [ ] items"
    prefix = "mdTask-#{:erlang.phash2(loose)}"

    assert html(loose) =~
             ~s(<li class="task"><input type="checkbox" disabled checked aria-labelledby="#{prefix}-0"> <p id="#{prefix}-0">loose</p></li>)

    # A box with no words keeps a name of its own.
    assert html("- [x] \n- [ ] b") =~ ~s(aria-label="Done")

    # Each id is given once, and the same in every render of the text.
    ids = Regex.scan(~r/ id="([^"]+)"/, out, capture: :all_but_first) |> List.flatten()
    assert ids == Enum.uniq(ids)
    assert html(text) == out
  end

  test "a table keeps its columns' alignment, as a class" do
    out = html("| a | b | c |\n|:-|:-:|-:|\n| 1 | 2 | 3 |")

    assert out =~ "<td>1</td>"
    assert out =~ ~s(<td class="align-center">2</td>)
    assert out =~ ~s(<td class="align-right">3</td>)
    refute out =~ "style"
  end

  describe "a document from a task's files" do
    @id "0b0c4f0e-6a56-4f0e-9d0c-3d1f8a1b2c3d"
    @path "/files/#{@id}/plans/plan.md"

    defp doc(text) do
      {:ok, document} = Markdown.document(text, @path)
      document
    end

    test "is rendered with its first heading as the title" do
      %{html: html, title: title} =
        doc("Intro\nline two\n\n# The *big* plan\n\n## Steps\n\n```elixir\nx = 1\n```")

      assert title == "The big plan"
      # A line break in a paragraph is not kept, as in any Markdown file.
      assert html =~ "<p>Intro\nline two</p>"
      assert html =~ ~s(<h1 id="md-the-big-plan">The <em>big</em> plan</h1>)
      assert html =~ ~s(<h2 id="md-steps">Steps</h2>)
      # A code block or a table may scroll sideways, so the keyboard can reach it.
      assert html =~ ~s(<pre tabindex="0"><code>x = 1</code></pre>)

      assert doc("No heading at all").title == nil
    end

    test "headings get anchors as GitHub makes them, each one once" do
      %{html: html} = doc("# Hello, World!\n\n## Hello World\n\n## Hello world")

      assert html =~ ~s(<h1 id="md-hello-world">)
      assert html =~ ~s(<h2 id="md-hello-world-1">)
      assert html =~ ~s(<h2 id="md-hello-world-2">)

      # A number already taken by a heading of its own is skipped.
      %{html: html} = doc("# Part-1\n\n## Part\n\n## Part\n\n## Part")
      ids = Regex.scan(~r/ id="([^"]+)"/, html, capture: :all_but_first) |> List.flatten()
      assert ids == ["md-part-1", "md-part", "md-part-2", "md-part-3"]
    end

    test "the title is the first heading, even inside a quote or a list" do
      assert doc("> # Quoted title\n\nText.\n\n# Later").title == "Quoted title"
      assert doc("- ## In a list\n\n# Later").title == "In a list"
      assert doc("> just a quote").title == nil
    end

    test "links to its own headings go to their anchors" do
      %{html: html} = doc("[down](#Next-Step) [self](plan.md#next-step)\n\n## Next step")

      assert html =~ ~s(<a class="doc-anchor" href="#md-next-step">down</a>)
      assert html =~ ~s(<a class="doc-anchor" href="#md-next-step">self</a>)
    end

    test "relative links and pictures come from the document's folder" do
      %{html: html} =
        doc(
          "[next](next.md) [up](../notes.md#Part-2) [page](out/report.html) [zip](../build.zip)\n\n" <>
            "![A chart](shots/chart.png)"
        )

      assert html =~
               ~s(<a class="file-markdown" href="/files/#{@id}/plans/next.md" target="_blank" rel="noopener" aria-haspopup="dialog">next</a>)

      assert html =~
               ~s(<a class="file-markdown" href="/files/#{@id}/notes.md#md-part-2" target="_blank" rel="noopener" aria-haspopup="dialog">up</a>)

      assert html =~ ~s(<a class="file-open" href="/files/#{@id}/plans/out/report.html")

      assert html =~
               ~s(<a class="file-download" href="/files/#{@id}/build.zip?download=1" download>)

      assert html =~
               ~s(<img src="/files/#{@id}/plans/shots/chart.png" alt="A chart" loading="lazy">)

      assert html =~ ~s(<a class="file-image" href="/files/#{@id}/plans/shots/chart.png")
    end

    test "a relative address that leaves the task's files goes nowhere" do
      other = Ecto.UUID.generate()

      for target <- [
            "../../#{other}/secret.md",
            "../../../../etc/passwd",
            "../..",
            "/settings",
            "javascript:alert(1)",
            "data:text/html,x",
            "//evil.example/x.md"
          ] do
        %{html: html} = doc("[go](#{target}) ![pic](#{target})")
        refute html =~ "<a ", target
        refute html =~ "<img", target
      end

      # Dots written with %2e are dots to a browser.
      for target <- [
            "%2e%2e/%2e%2e/#{other}/secret.md",
            ".%2E/.%2e/.%2e/.%2e/settings",
            "%2E%2E/%2E%2E/%2E%2E/x.png",
            "..%2f..%2f#{other}%2fsecret.md"
          ] do
        %{html: html} = doc("[go](#{target}) ![pic](#{target})")
        refute html =~ "<a ", target
        refute html =~ "<img", target
      end

      assert doc("[n](%2E%2E/notes.md) ![c](./shots/./chart.png)").html =~
               ~s(<a class="file-markdown" href="/files/#{@id}/notes.md")

      assert doc("![c](./shots/./chart.png)").html =~
               ~s(<img src="/files/#{@id}/plans/shots/chart.png")

      # A path from the top of the server is judged as in a message.
      assert doc("[other](/files/#{other}/a.md)").html =~
               ~s(<a class="file-markdown" href="/files/#{other}/a.md")
    end

    test "external links open in a new tab, and HTML in the text stays text" do
      %{html: html} =
        doc(~S|[site](https://example.com) <script>alert(1)</script> <img src=x onerror="x">|)

      assert html =~
               ~s(<a href="https://example.com" target="_blank" rel="noopener noreferrer nofollow">site</a>)

      refute html =~ "<script"
      refute html =~ "<img"
      refute html =~ ~s(onerror=")
    end
  end

  describe "a reference link used many times" do
    @id "0b0c4f0e-6a56-4f0e-9d0c-3d1f8a1b2c3d"

    # About 22 KB of text whose links name a 10 KB address 2,000 times:
    # tens of megabytes of HTML if nothing stops it. Each line is a
    # paragraph, since the parser's time grows with the square of the
    # links in one.
    defp bomb(definition) do
      String.duplicate("![a][r] [b][r]\n\n", 1_000) <> "[r]: " <> definition <> "\n"
    end

    test "stops a document's render when the HTML would be too large" do
      long = String.duplicate("x", 10_000)

      for definition <- ["/files/#{@id}/#{long}.png", "https://example.com/#{long}"] do
        assert {:error, :too_large} = Markdown.document(bomb(definition), "/files/#{@id}/a.md")
      end

      # Within the budget it renders.
      assert {:ok, %{html: html}} =
               Markdown.document(bomb("https://example.com/x"), "/files/#{@id}/a.md")

      assert html =~ ~s(<a href="https://example.com/x")

      assert {:error, :too_large} =
               Markdown.document(bomb("https://example.com/x"), "/files/#{@id}/a.md",
                 max_bytes: 10_000
               )
    end

    test "stops a render at its time limit" do
      # A render that waits works nothing, so the time it is given is all
      # that its end can wait for, on a busy machine too.
      test = self()

      {time, result} =
        :timer.tc(fn ->
          Markdown.within(1_000, 100, fn ->
            send(test, {:render, self()})
            Process.sleep(:infinity)
          end)
        end)

      assert result == :too_large
      assert_received {:render, render}
      refute Process.alive?(render)
      assert time >= 100_000 and time < 1_000_000

      # One that ends within its time is left to.
      assert Markdown.within(1_000, 5_000, fn -> Process.sleep(50) && :done end) == {:ok, :done}
    end

    test "gives a document's render the time limit it was asked for" do
      # Two thousand links in one paragraph take a fast machine's parser
      # about six seconds, which is over the five a document has unless
      # told otherwise. The parser's heap is large by then and takes a
      # slow machine a moment to give back, so this shows only that the
      # limit asked for was the one used; the test above times the stop.
      text = String.duplicate("[b][r] ", 2_000) <> "\n\n[r]: https://example.com/x\n"

      {time, result} =
        :timer.tc(fn -> Markdown.document(text, "/files/#{@id}/a.md", timeout: 100) end)

      assert result == {:error, :too_large}
      assert time < 4_000_000
    end

    test "shows a message as it was written when its HTML would be too large" do
      text = bomb("https://example.com/" <> String.duplicate("x", 10_000))
      out = html(text)

      refute out =~ "<a "
      refute out =~ "<img"
      assert out =~ "[r]: https://example.com/xxx"
      assert byte_size(out) < 2 * byte_size(text)

      # The same text with a short address is rendered.
      assert html(bomb("https://example.com/x")) =~ ~s(<a href="https://example.com/x")
    end
  end

  test "attributes never come from the text" do
    out = html(~S|<a href="https://example.com" onclick="alert(1)" style="x">go</a>|)
    refute out =~ "onclick"
    refute out =~ "style"
  end

  test "escapes what is not Markdown" do
    assert html("1 < 2 & 3 > 2") =~ "1 &lt; 2 &amp; 3 &gt; 2"
    assert html("") == ""
  end
end
