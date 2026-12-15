defmodule JosephWeb.Markdown.KeptTest do
  @moduledoc """
  What `JosephWeb.Markdown.to_html/1` keeps in the cache every page shares.
  Not async: it counts that cache's entries, which any other test that
  draws a message adds to.
  """

  use ExUnit.Case, async: false

  alias JosephWeb.Markdown
  alias JosephWeb.Markdown.Cache

  test "keeps what it rendered, under the text" do
    text = "Kept **once** #{System.unique_integer([:positive])}"
    before = Cache.size().entries

    assert {:safe, html} = Markdown.to_html(text)
    assert IO.iodata_to_binary(html) =~ "<strong>once</strong>"
    assert Cache.size().entries == before + 1

    assert Markdown.to_html(text) == {:safe, IO.iodata_to_binary(html)}
    assert Cache.size().entries == before + 1

    assert {:safe, other} = Markdown.to_html(text <> "!")
    assert IO.iodata_to_binary(other) =~ "!"
    assert Cache.size().entries == before + 2
  end

  test "a text shown as it was written, because it would not render, is not kept" do
    # One long address used more often than the render's budget lets it
    # be written.
    address = "https://example.com/" <> String.duplicate("x", 10_000)
    text = "[r]: #{address}\n\n" <> String.duplicate("[a][r] ", 400)
    before = Cache.size().entries

    assert {:safe, html} = Markdown.to_html(text)
    refute IO.iodata_to_binary(html) =~ "<a "
    assert Cache.size().entries == before
  end
end
