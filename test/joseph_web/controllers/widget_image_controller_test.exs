defmodule JosephWeb.WidgetImageControllerTest do
  use JosephWeb.ConnCase

  import Joseph.ImageFixtures

  alias Joseph.Widgets
  alias Joseph.Widgets.Images

  @spec_json %{
    "title" => "Radar",
    "body" => %{"type" => "image", "source" => "radar.png", "alt" => "Rain radar"}
  }

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-widgetimgc-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("radar", @spec_json, by: "joseph")
    {:ok, widget} = Widgets.set_data("radar", %{}, images: %{"radar.png" => {:bytes, png(6, 4)}})
    %{dir: Path.join(root, "widgets"), meta: widget.images["radar.png"]}
  end

  test "serves the image with its type, nosniff and a closed CSP", %{conn: conn} do
    conn = get(conn, "/widgets/radar/images/radar.png")

    assert response(conn, 200) == png(6, 4)
    assert get_resp_header(conn, "content-type") == ["image/png"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    assert get_resp_header(conn, "cross-origin-resource-policy") == ["same-origin"]
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
    assert get_resp_header(conn, "etag") == [~s("#{Images.digest(png(6, 4))}")]
  end

  test "an address with the current version may be kept; a changed image gets a new one",
       %{conn: conn, meta: meta} do
    v = Images.version(meta)
    conn1 = get(conn, "/widgets/radar/images/radar.png?v=#{v}")
    assert get_resp_header(conn1, "cache-control") == ["private, max-age=604800, immutable"]

    {:ok, widget} = Widgets.set_data("radar", %{}, images: %{"radar.png" => {:bytes, png(7, 4)}})
    new_v = Images.version(widget.images["radar.png"])
    assert new_v != v

    # The old address is no longer kept for long.
    old = get(conn, "/widgets/radar/images/radar.png?v=#{v}")
    assert get_resp_header(old, "cache-control") == ["private, no-cache"]
    assert response(old, 200) == png(7, 4)
  end

  test "an unchanged image is answered 304 by its ETag", %{conn: conn} do
    etag = ~s("#{Images.digest(png(6, 4))}")
    conn = conn |> put_req_header("if-none-match", etag) |> get("/widgets/radar/images/radar.png")
    assert response(conn, 304) == ""
  end

  test "what is not an image the widget holds is not found", %{conn: conn, dir: dir} do
    File.write!(Path.join(dir, "radar/images/byhand.png"), png(2, 2))
    File.write!(Path.join(dir, "outside.png"), png(2, 2))

    for path <- [
          "/widgets/radar/images/missing.png",
          "/widgets/radar/images/byhand.png",
          "/widgets/radar/images/..%2f..%2foutside.png",
          "/widgets/radar/images/radar.svg",
          "/widgets/nope/images/radar.png",
          "/widgets/..%2fradar/images/radar.png",
          "/widgets/radar/images/widget.md",
          "/widgets/radar/images/data.json"
        ] do
      assert conn |> get(path) |> response(404), path
    end
  end

  test "a link in the image's place is not followed", %{conn: conn, dir: dir} do
    path = Path.join(dir, "radar/images/radar.png")
    target = Path.join(dir, "elsewhere.png")
    File.cp!(path, target)
    File.rm!(path)
    File.ln_s!(target, path)

    assert conn |> get("/widgets/radar/images/radar.png") |> response(404)
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert redirected_to(get(conn, "/widgets/radar/images/radar.png")) == "/login"
  end
end
