defmodule Joseph.Workspaces.IconFinderTest do
  use ExUnit.Case, async: true

  import Joseph.ImageFixtures

  alias Joseph.Workspaces.IconFinder

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>)

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-iconfinder-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp put(root, path, bytes) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  test "a project with no favicon has none", %{root: root} do
    put(root, "README.md", "# Nothing here")
    put(root, "public/logo.png", png(64, 64))
    assert IconFinder.find(root) == :none
  end

  test "an SVG favicon is taken before a larger PNG", %{root: root} do
    put(root, "priv/static/favicon.ico", png(64, 64))
    put(root, "priv/static/images/icon-512.png", png(512, 512))
    put(root, "src/lib/assets/favicon.svg", @svg)

    assert {:ok, %{type: "image/svg+xml", origin: "src/lib/assets/favicon.svg"}} =
             IconFinder.find(root)
  end

  test "of raster favicons the largest is taken", %{root: root} do
    put(root, "static/favicon.png", png(32, 32))
    put(root, "static/icons/icon-192.png", png(192, 192))
    put(root, "public/apple-touch-icon.png", png(180, 180))

    assert {:ok, %{type: "image/png", width: 192, origin: "static/icons/icon-192.png"}} =
             IconFinder.find(root)
  end

  test "the icons a manifest lists are found, without a maskable one", %{root: root} do
    put(root, "static/manifest.json", ~s({"icons": [
      {"src": "/pics/app-192.png", "sizes": "192x192"},
      {"src": "/pics/round.png", "sizes": "512x512", "purpose": "maskable"}
    ]}))

    put(root, "static/pics/app-192.png", png(192, 192))
    put(root, "static/pics/round.png", png(512, 512))

    assert {:ok, %{width: 192, origin: "static/pics/app-192.png"}} = IconFinder.find(root)
  end

  test "the icon an index.html links is found", %{root: root} do
    put(root, "public/index.html", """
    <!doctype html><html><head>
      <link rel="stylesheet" href="/site.css">
      <link href="brand/mark.svg?v=3" rel="shortcut icon" type="image/svg+xml">
      <link rel="icon" href="https://cdn.example.com/elsewhere.png">
    </head></html>
    """)

    put(root, "public/brand/mark.svg", @svg)

    assert {:ok, %{type: "image/svg+xml", origin: "public/brand/mark.svg"}} =
             IconFinder.find(root)
  end

  test "a SvelteKit app.html's %sveltekit.assets% link is found in static", %{root: root} do
    put(root, "src/app.html", ~s(<link rel="icon" href="%sveltekit.assets%/brand.png" />))
    put(root, "static/brand.png", png(96, 96))

    assert {:ok, %{origin: "static/brand.png"}} = IconFinder.find(root)
  end

  test "an ICO favicon gives the PNG inside it", %{root: root} do
    png = png(48, 48)

    ico =
      <<0, 0, 1, 0, 1::little-16, 48, 48, 0, 0, 1::little-16, 32::little-16,
        byte_size(png)::little-32, 22::little-32>> <> png

    put(root, "favicon.ico", ico)
    assert {:ok, %{type: "image/png", data: ^png, origin: "favicon.ico"}} = IconFinder.find(root)
  end

  test "an unsafe or broken favicon is passed over", %{root: root} do
    put(
      root,
      "static/favicon.svg",
      ~s{<svg xmlns="http://www.w3.org/2000/svg"><script>x()</script></svg>}
    )

    put(root, "static/favicon.png", "not a png")
    put(root, "static/favicon-16.png", png(16, 16))

    assert {:ok, %{origin: "static/favicon-16.png"}} = IconFinder.find(root)
  end

  test "a link is not followed, in the project or out of it", %{root: root} do
    outside = Path.join(root <> "-outside", "secret.png")
    File.mkdir_p!(Path.dirname(outside))
    File.write!(outside, png(64, 64))
    on_exit(fn -> File.rm_rf!(Path.dirname(outside)) end)

    File.mkdir_p!(Path.join(root, "static"))
    File.ln_s!(outside, Path.join(root, "static/favicon.png"))

    put(
      root,
      "public/index.html",
      ~s(<link rel="icon" href="../../#{Path.basename(root)}-outside/secret.png">)
    )

    assert IconFinder.find(root) == :none
  end

  test "a manifest with an odd purpose is read, not a crash", %{root: root} do
    put(root, "static/manifest.json", ~s({"icons": [
      {"src": "/a.png", "purpose": {"any": true}},
      {"src": "/b.png", "purpose": ["any", "maskable"]},
      {"src": "/c.png", "purpose": 7},
      "not an icon",
      {"src": 12}
    ]}))

    put(root, "static/a.png", png(64, 64))
    put(root, "static/b.png", png(512, 512))
    put(root, "static/c.png", png(32, 32))

    assert {:ok, %{width: 64, origin: "static/a.png"}} = IconFinder.find(root)
  end

  test "a folder that is a link is not looked in, on the way or at the end", %{root: root} do
    outside = root <> "-elsewhere"
    on_exit(fn -> File.rm_rf!(outside) end)
    put(outside, "pics/favicon.png", png(64, 64))
    put(outside, "static/favicon.png", png(64, 64))

    # `public` leads out of the project; `static/pics` sits under a real
    # `static` but is itself a link.
    File.ln_s!(outside, Path.join(root, "public"))
    File.mkdir_p!(Path.join(root, "static"))
    File.ln_s!(Path.join(outside, "pics"), Path.join(root, "static/pics"))

    put(root, "static/manifest.json", ~s({"icons": [{"src": "/pics/favicon.png"}]}))
    assert IconFinder.candidates(root) == []
    assert IconFinder.find(root) == :none

    # An address through a linked folder does not hide a real file in a
    # later folder a site is served from.
    put(root, "priv/static/pics/favicon.png", png(48, 48))
    assert {:ok, %{origin: "priv/static/pics/favicon.png"}} = IconFinder.find(root)
  end

  test "addresses that name no file take no place among the candidates", %{root: root} do
    refs = for i <- 1..100, do: ~s({"src": "/missing-#{i}.png"})
    put(root, "static/manifest.json", ~s({"icons": [#{Enum.join(refs, ",")}]}))
    put(root, "static/favicon.svg", @svg)

    assert IconFinder.candidates(root) == [["static", "favicon.svg"]]
    assert {:ok, %{origin: "static/favicon.svg"}} = IconFinder.find(root)
  end

  test "the work is bounded: 40 pictures, 8 pages or manifests, 16 icons from each",
       %{root: root} do
    for i <- 1..60, do: put(root, "public/favicon-#{i}.png", png(16, 16))
    assert length(IconFinder.candidates(root)) == 40

    File.rm_rf!(Path.join(root, "public"))

    # A manifest in each of ten folders, each naming its own picture; only
    # the first eight are read.
    dirs =
      ~w(public static priv/static assets assets/static app app/static app/public src src/assets)

    for dir <- dirs do
      slug = String.replace(dir, "/", "-")
      put(root, "#{dir}/manifest.json", ~s({"icons": [{"src": "#{slug}.png"}]}))
      put(root, "#{dir}/#{slug}.png", png(16, 16))
    end

    found = IconFinder.candidates(root) |> Enum.map(&List.last/1)
    assert length(found) == 8
    refute "src.png" in found
    refute "src-assets.png" in found

    # At most 16 icons are taken from one manifest.
    File.rm_rf!(root)
    refs = for i <- 1..30, do: ~s({"src": "i#{i}.png"})
    put(root, "static/manifest.json", ~s({"icons": [#{Enum.join(refs, ",")}]}))
    for i <- 1..30, do: put(root, "static/i#{i}.png", png(16, 16))
    assert length(IconFinder.candidates(root)) == 16
  end
end
