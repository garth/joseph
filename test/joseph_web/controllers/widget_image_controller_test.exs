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

  test "a copy may be kept but is checked each time, even at the current address",
       %{conn: conn, meta: meta} do
    v = Images.version(meta)
    conn1 = get(conn, "/widgets/radar/images/radar.png?v=#{v}")
    assert response(conn1, 200) == png(6, 4)
    assert get_resp_header(conn1, "cache-control") == ["private, no-cache"]

    {:ok, widget} = Widgets.set_data("radar", %{}, images: %{"radar.png" => {:bytes, png(7, 4)}})
    assert Images.version(widget.images["radar.png"]) != v

    old = get(conn, "/widgets/radar/images/radar.png?v=#{v}")
    assert get_resp_header(old, "cache-control") == ["private, no-cache"]
    assert response(old, 200) == png(7, 4)
  end

  test "an unchanged image is answered 304 by its ETag, weak, in a list or *", %{conn: conn} do
    sha = Images.digest(png(6, 4))

    for header <- [~s("#{sha}"), ~s(W/"#{sha}"), ~s("other", "#{sha}"), ~s("a",W/"#{sha}"), "*"] do
      conn =
        conn |> put_req_header("if-none-match", header) |> get("/widgets/radar/images/radar.png")

      assert response(conn, 304) == "", header
      assert get_resp_header(conn, "etag") == [~s("#{sha}")]
    end

    conn =
      conn
      |> put_req_header("if-none-match", ~s("other", W/"another"))
      |> get("/widgets/radar/images/radar.png")

    assert response(conn, 200) == png(6, 4)
  end

  test "a browser asking for image types is answered", %{conn: conn} do
    for accept <- ["image/png", "image/*", "image/avif,image/webp,image/apng,*/*;q=0.8"] do
      conn = conn |> put_req_header("accept", accept) |> get("/widgets/radar/images/radar.png")
      assert response(conn, 200) == png(6, 4), accept
    end
  end

  test "the right bytes under a second name are not served", %{conn: conn, dir: dir} do
    path = Path.join(dir, "radar/images/radar.png")
    other = Path.join(dir, "second-name.png")
    File.ln!(path, other)

    assert conn |> get("/widgets/radar/images/radar.png") |> response(404)

    File.rm!(other)
    assert conn |> get("/widgets/radar/images/radar.png") |> response(200)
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
