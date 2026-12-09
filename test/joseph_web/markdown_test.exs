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

    test "a file address on another host is an ordinary link" do
      out = html("[x](https://evil.example/files/#{@id}/build.zip)")
      refute out =~ "file-download"
      assert out =~ ~s(href="https://evil.example/files/#{@id}/build.zip")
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
