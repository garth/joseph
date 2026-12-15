defmodule JosephWeb.Markdown.CacheTest do
  use ExUnit.Case, async: true

  alias JosephWeb.Markdown.Cache

  # A cache of the test's own, small enough to fill.
  defp cache(max_bytes) do
    name = :"cache_#{System.unique_integer([:positive])}"
    start_supervised!({Cache, name: name, max_bytes: max_bytes})
    name
  end

  defp key(text), do: :crypto.hash(:sha256, text)

  test "a text is rendered once and then given from the cache" do
    cache = cache(10_000)
    test = self()

    render = fn ->
      send(test, :rendered)
      {:ok, ["<p>", "hello", "</p>"]}
    end

    assert Cache.fetch(cache, key("hello"), render) == {:ok, "<p>hello</p>"}
    assert Cache.fetch(cache, key("hello"), render) == {:ok, "<p>hello</p>"}
    assert_received :rendered
    refute_received :rendered
    assert Cache.size(cache) == %{entries: 1, bytes: 12}
  end

  test "a render that failed is given back and not kept" do
    cache = cache(10_000)

    assert Cache.fetch(cache, key("slow"), fn -> :too_large end) == :too_large
    assert Cache.size(cache) == %{entries: 0, bytes: 0}
    assert Cache.fetch(cache, key("slow"), fn -> {:ok, "<p>slow</p>"} end) == {:ok, "<p>slow</p>"}
  end

  test "past its size the cache drops what was read longest ago" do
    cache = cache(1_000)
    html = fn name -> String.duplicate(name, 100) end

    for name <- ~w(a b c d e f g h i j) do
      assert {:ok, _html} = Cache.fetch(cache, key(name), fn -> {:ok, html.(name)} end)
    end

    assert Cache.size(cache) == %{entries: 10, bytes: 1_000}

    # Read again, so that it is the newest when the next one tips the cache
    # over.
    assert {:ok, _html} = Cache.fetch(cache, key("a"), fn -> flunk("a was kept") end)
    assert {:ok, _html} = Cache.fetch(cache, key("k"), fn -> {:ok, html.("k")} end)
    # The trim runs in the cache's own process, after this call.
    :sys.get_state(cache)

    assert %{bytes: bytes, entries: entries} = Cache.size(cache)
    assert bytes <= 750
    assert entries == div(bytes, 100)

    kept? = fn name ->
      test = self()

      Cache.fetch(cache, key(name), fn ->
        send(test, {:gone, name})
        {:ok, html.(name)}
      end)

      receive do
        {:gone, ^name} -> false
      after
        0 -> true
      end
    end

    assert kept?.("a")
    assert kept?.("k")
    refute kept?.("b")
  end

  test "a result too large for the cache is given back and not kept" do
    cache = cache(800)
    large = String.duplicate("x", 101)

    assert Cache.fetch(cache, key("large"), fn -> {:ok, large} end) == {:ok, large}
    assert Cache.size(cache) == %{entries: 0, bytes: 0}
  end

  test "clear/1 empties it" do
    cache = cache(10_000)
    assert {:ok, _html} = Cache.fetch(cache, key("a"), fn -> {:ok, "a"} end)
    assert Cache.clear(cache) == :ok
    assert Cache.size(cache) == %{entries: 0, bytes: 0}
    assert Cache.fetch(cache, key("a"), fn -> {:ok, "b"} end) == {:ok, "b"}
  end

  test "with no cache running every call renders" do
    assert Cache.fetch(:no_such_cache, key("a"), fn -> {:ok, ["a", "b"]} end) == {:ok, "ab"}
    assert Cache.fetch(:no_such_cache, key("a"), fn -> {:ok, "c"} end) == {:ok, "c"}
  end
end
