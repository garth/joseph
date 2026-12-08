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
