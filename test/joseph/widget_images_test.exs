defmodule Joseph.WidgetImagesTest do
  use Joseph.DataCase

  import Joseph.ImageFixtures
  import Joseph.SessionHelpers

  alias Joseph.Files
  alias Joseph.Widgets
  alias Joseph.Widgets.{Images, Spec}

  @radar %{
    "title" => "Rain radar",
    "data" => %{"values" => %{"radar" => "string", "count" => "number"}},
    "body" => %{
      "type" => "image",
      "source" => %{"$value" => "radar"},
      "alt" => "Rain radar map of the region",
      "caption" => "Darker is heavier",
      "aspect" => "4:3",
      "fit" => "cover"
    }
  }

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-widgetimg-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    %{dir: Path.join(root, "widgets")}
  end

  defp limits, do: Widgets.limits()

  describe "telling an image by its bytes" do
    test "PNG, GIF, JPEG and the three kinds of WebP, with their sizes" do
      assert {:ok, "image/png", 30, 20} = Images.sniff(png(30, 20))
      assert {:ok, "image/gif", 1, 1} = Images.sniff(gif())
      assert {:ok, "image/gif", 300, 200} = Images.sniff(gif(300, 200))
      assert {:ok, "image/jpeg", 640, 480} = Images.sniff(jpeg(640, 480))
      assert {:ok, "image/webp", 800, 600} = Images.sniff(webp(800, 600, :lossy))
      assert {:ok, "image/webp", 800, 600} = Images.sniff(webp(800, 600, :lossless))
      assert {:ok, "image/webp", 4000, 3000} = Images.sniff(webp(4000, 3000, :extended))
    end

    test "SVG, HTML, text and a cut-off header are not images" do
      for bytes <- [
            svg(),
            "<!doctype html><img src=x onerror=alert(1)>",
            "hello",
            "",
            binary_part(png(4, 4), 0, 12),
            <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2>>
          ] do
        assert Images.sniff(bytes) == :error
      end
    end

    test "check/3 wants the extension of the type the bytes are" do
      assert {:ok, meta} = Images.check("radar.png", png(4, 3), limits())
      assert meta["type"] == "image/png"
      assert meta["width"] == 4 and meta["height"] == 3
      assert meta["sha256"] == Images.digest(png(4, 3))

      assert {:ok, _} = Images.check("photo.jpg", jpeg(10, 10), limits())
      assert {:ok, _} = Images.check("photo.jpeg", jpeg(10, 10), limits())

      assert {:error, text} = Images.check("radar.jpg", png(4, 3), limits())
      assert text =~ "PNG"
      assert text =~ ".png"

      assert {:error, text} = Images.check("logo.png", svg(), limits())
      assert text =~ "SVG"
      assert {:error, _} = Images.check("logo.svg", svg(), limits())
      assert {:error, _} = Images.check("../x.png", png(1, 1), limits())
      assert {:error, _} = Images.check("Radar.PNG", png(1, 1), limits())
    end

    test "check/3 refuses an image over the size or side limits, never trims" do
      small = Keyword.merge(limits(), max_image_bytes: 100)
      assert {:error, text} = Images.check("big.png", png(40, 40), small)
      assert text =~ "over the limit of 100"

      assert {:error, text} = Images.check("wide.webp", webp(5000, 10, :extended), limits())
      assert text =~ "5000 by 10"
    end
  end

  describe "the image node" do
    test "takes a literal name or a binding to a string value" do
      assert {:ok, _} = Spec.validate(@radar)
      assert {:ok, _} = Spec.validate(put_in(@radar, ["body", "source"], "radar.webp"))
      assert {:ok, _} = Spec.validate(put_in(@radar, ["body", "alt"], %{"$value" => "radar"}))
    end

    test "a bad source is refused with its path" do
      for source <- ["radar.svg", "https://example.com/r.png", "../radar.png", 42] do
        assert {:error, [%{path: "/body/source"}]} =
                 Spec.validate(put_in(@radar, ["body", "source"], source))
      end

      assert {:error, [%{path: "/body/source/$value", message: message}]} =
               Spec.validate(put_in(@radar, ["body", "source"], %{"$value" => "count"}))

      assert message =~ "is a number"
    end

    test "alt is required, a line of at most 200 characters" do
      assert {:error, [%{path: "/body/alt", message: "is required"}]} =
               Spec.validate(update_in(@radar, ["body"], &Map.delete(&1, "alt")))

      assert {:error, [%{path: "/body/alt"}]} =
               Spec.validate(put_in(@radar, ["body", "alt"], String.duplicate("a", 201)))

      assert {:error, [%{path: "/body/alt"}]} =
               Spec.validate(put_in(@radar, ["body", "alt"], "two\nlines"))
    end

    test "an empty alt needs decorative true, and decorative needs an empty alt" do
      assert {:error, [%{path: "/body/decorative", message: message}]} =
               Spec.validate(put_in(@radar, ["body", "alt"], ""))

      assert message =~ "decorative"

      decorative =
        update_in(@radar, ["body"], &Map.merge(&1, %{"alt" => "", "decorative" => true}))

      assert {:ok, _} = Spec.validate(decorative)

      assert {:error, [%{path: "/body/alt"}]} =
               Spec.validate(put_in(@radar, ["body", "decorative"], true))
    end

    test "aspect and height cannot be given together; fit and the rest are enums" do
      assert {:error, [%{path: "/body/height"}]} =
               Spec.validate(put_in(@radar, ["body", "height"], "m"))

      assert {:ok, _} =
               Spec.validate(
                 update_in(
                   @radar,
                   ["body"],
                   &(&1 |> Map.delete("aspect") |> Map.put("height", "s"))
                 )
               )

      assert {:error, [%{path: "/body/fit"}]} =
               Spec.validate(put_in(@radar, ["body", "fit"], "fill"))

      assert {:error, [%{path: "/body/aspect"}]} =
               Spec.validate(put_in(@radar, ["body", "aspect"], "5:4"))

      assert {:error, [%{path: "/body/src"}]} =
               Spec.validate(put_in(@radar, ["body", "src"], "x"))
    end

    test "the JSON Schema has the image node, made from the same table" do
      schema = Spec.json_schema()
      image = schema["$defs"]["image"]
      assert image["required"] == ["type", "source", "alt"]
      assert image["properties"]["fit"] == %{"enum" => ["contain", "cover"]}

      assert %{"type" => "string", "pattern" => pattern} =
               hd(image["properties"]["source"]["anyOf"])

      assert Regex.match?(Regex.compile!(pattern), "radar.png")
      refute Regex.match?(Regex.compile!(pattern), "radar.svg")
      assert %{"not" => %{"required" => ["aspect", "height"]}} in image["allOf"]
    end

    test "alt and caption that look like a secret are refused" do
      spec = put_in(@radar, ["body", "caption"], "password: hunter2hunter2")
      assert {:error, :secret} = Widgets.create("radar", spec)
    end
  end

  describe "writing images" do
    setup do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph")
      :ok
    end

    test "an image is written to the widget's folder and described in data.json", %{dir: dir} do
      bytes = png(8, 6)

      assert {:ok, widget} =
               Widgets.set_data("radar", %{"radar" => "radar.png"},
                 images: %{"radar.png" => {:bytes, bytes}}
               )

      assert widget.images["radar.png"]["width"] == 8
      assert File.read!(Path.join(dir, "radar/images/radar.png")) == bytes

      data = dir |> Path.join("radar/data.json") |> File.read!() |> Jason.decode!()
      assert data["images"]["radar.png"]["type"] == "image/png"
      assert data["images"]["radar.png"]["bytes"] == byte_size(bytes)
      assert data["images"]["radar.png"]["sha256"] == Images.digest(bytes)

      assert {:ok, read} = Widgets.get("radar")
      assert read.images == widget.images
      assert {:ok, ^bytes, %{"type" => "image/png"}} = Widgets.image("radar", "radar.png")
    end

    test "SVG, a wrong extension and a bad name are refused with their paths", %{dir: dir} do
      assert {:error, {:invalid_data, problems}} =
               Widgets.set_data("radar", %{},
                 images: %{
                   "logo.png" => {:bytes, svg()},
                   "photo.gif" => {:bytes, png(2, 2)},
                   "Bad Name.png" => {:bytes, png(2, 2)}
                 }
               )

      assert Enum.map(problems, & &1.path) |> Enum.sort() ==
               ["/images/Bad Name.png", "/images/logo.png", "/images/photo.gif"]

      refute File.exists?(Path.join(dir, "radar/images"))
    end

    test "too many images, or a widget over its size, is refused whole" do
      Application.put_env(:joseph, :widgets, max_images: 2)

      assert {:ok, _} =
               Widgets.set_data("radar", %{},
                 images: %{"a.png" => {:bytes, png(2, 2)}, "b.png" => {:bytes, png(2, 2)}}
               )

      assert {:error, {:limit, text}} =
               Widgets.set_data("radar", %{}, images: %{"c.png" => {:bytes, png(2, 2)}})

      assert text =~ "3 images of 2"

      # Replacing one, or removing one to make room, is fine.
      assert {:ok, _} =
               Widgets.set_data("radar", %{},
                 images: %{"a.png" => nil, "c.png" => {:bytes, png(2, 2)}}
               )

      Application.put_env(:joseph, :widgets, max_widget_bytes: 2_000)

      assert {:error, {:limit, text}} =
               Widgets.set_data("radar", %{},
                 images: %{"d.png" => {:bytes, png(40, 40, fn x, y -> {x * 7, y * 5, x * y} end)}}
               )

      assert text =~ "radar would be"
      assert {:ok, widget} = Widgets.get("radar")
      assert Map.keys(widget.images) |> Enum.sort() == ["b.png", "c.png"]
    end

    test "null removes an image and its file; the others stay", %{dir: dir} do
      {:ok, _} =
        Widgets.set_data("radar", %{},
          images: %{"a.png" => {:bytes, png(2, 2)}, "b.png" => {:bytes, png(3, 3)}}
        )

      assert {:ok, widget} = Widgets.set_data("radar", %{}, images: %{"a.png" => nil})
      assert Map.keys(widget.images) == ["b.png"]
      refute File.exists?(Path.join(dir, "radar/images/a.png"))
      assert File.exists?(Path.join(dir, "radar/images/b.png"))
    end

    test "a dry run checks the image and writes nothing", %{dir: dir} do
      assert {:ok, _} =
               Widgets.set_data("radar", %{},
                 images: %{"a.png" => {:bytes, png(2, 2)}},
                 dry_run: true
               )

      refute File.exists?(Path.join(dir, "radar/images/a.png"))
      assert {:ok, %{images: images}} = Widgets.get("radar")
      assert images == %{}
    end

    test "images are data: they outlive a new spec and come back with a restore" do
      {:ok, _} = Widgets.set_data("radar", %{}, images: %{"a.png" => {:bytes, png(2, 2)}})
      {:ok, _} = Widgets.update("radar", put_in(@radar, ["title"], "Radar"))
      assert {:ok, %{images: %{"a.png" => _}}} = Widgets.get("radar")

      {:ok, _} = Widgets.delete("radar")
      assert Widgets.image("radar", "a.png") == :error
      {:ok, _} = Widgets.restore("radar")
      assert {:ok, _bytes, _meta} = Widgets.image("radar", "a.png")
    end

    test "an image missing from the folder is left out and named", %{dir: dir} do
      {:ok, _} = Widgets.set_data("radar", %{}, images: %{"a.png" => {:bytes, png(2, 2)}})
      File.rm!(Path.join(dir, "radar/images/a.png"))

      assert {:ok, widget} = Widgets.get("radar")
      assert widget.images == %{}
      assert [%{path: "images/a.png"}] = widget.problems
    end

    test "an image replaced by other bytes or by a link is not served", %{dir: dir} do
      red = png(2, 2, fn _x, _y -> {255, 0, 0} end, compress: :none)
      blue = png(2, 2, fn _x, _y -> {0, 0, 255} end, compress: :none)
      assert byte_size(red) == byte_size(blue) and red != blue

      {:ok, _} = Widgets.set_data("radar", %{}, images: %{"a.png" => {:bytes, red}})
      path = Path.join(dir, "radar/images/a.png")
      assert {:ok, ^red, _meta} = Widgets.image("radar", "a.png")

      # Another real PNG of the same size and type: only its SHA-256 differs
      # from what data.json holds.
      File.write!(path, blue)
      assert Widgets.image("radar", "a.png") == :error

      # The same size, so data.json still matches, but not a PNG.
      File.write!(path, String.duplicate("<", byte_size(red)))
      assert Widgets.image("radar", "a.png") == :error

      # The right bytes, but under a second name (a hard link).
      outside = Path.join(Path.dirname(dir), "linked.png")
      File.write!(outside, red)
      File.rm!(path)
      File.ln!(outside, path)
      assert Widgets.image("radar", "a.png") == :error

      outside = Path.join(Path.dirname(dir), "outside.png")
      File.write!(outside, png(2, 2))
      File.rm!(path)
      File.ln_s!(outside, path)
      assert Widgets.image("radar", "a.png") == :error

      # A file put there by hand, which data.json does not name.
      File.write!(Path.join(dir, "radar/images/b.png"), png(2, 2))
      assert Widgets.image("radar", "b.png") == :error
    end
  end

  describe "where the bytes come from" do
    setup do
      task = create_session(%{harness: "claude-code", name: "radar"})
      other = create_session(%{harness: "claude-code", name: "other"})
      File.write!(Path.join(Files.dir(task.id), "radar.png"), png(4, 4))
      File.mkdir_p!(Path.join(Files.dir(task.id), "out dir"))
      File.write!(Path.join(Files.dir(task.id), "out dir/map.png"), png(5, 5))
      File.write!(Path.join(Files.dir(other.id), "secret.png"), png(6, 6))

      on_exit(fn ->
        Files.remove(task.id)
        Files.remove(other.id)
      end)

      %{task: task, other: other}
    end

    test "a task names a file in its own files area by path or by address", %{task: task} do
      scope = {:task, task.id}
      assert {:ok, bytes} = Images.read_source("radar.png", scope, limits())
      assert bytes == png(4, 4)
      assert {:ok, _} = Images.read_source("/files/#{task.id}/radar.png", scope, limits())
      assert {:ok, _} = Images.read_source(Files.url(task.id, "out dir/map.png"), scope, limits())
      assert {:ok, _} = Images.read_source("out dir/map.png", scope, limits())
    end

    test "a task cannot name another task's files; Joseph can", %{task: task, other: other} do
      assert {:error, text} =
               Images.read_source("/files/#{other.id}/secret.png", {:task, task.id}, limits())

      assert text =~ "its own files area"
      assert {:ok, _} = Images.read_source("/files/#{other.id}/secret.png", :any, limits())

      # Joseph gives an address, never a bare path.
      assert {:error, _} = Images.read_source("secret.png", :any, limits())
    end

    test "nothing is fetched from another address", %{task: task} do
      for source <- [
            "https://example.com/files/#{task.id}/radar.png",
            "http://169.254.169.254/latest",
            "file:///etc/passwd",
            "data:image/png;base64,AAAA",
            "//example.com/files/#{task.id}/radar.png"
          ] do
        assert {:error, _} = Images.read_source(source, :any, limits())
      end
    end

    test "a path that climbs out or passes through a link is refused", %{task: task} do
      scope = {:task, task.id}
      File.ln_s!("/etc", Path.join(Files.dir(task.id), "etc"))

      for source <- [
            "../#{task.id}/radar.png",
            "/files/#{task.id}/../#{task.id}/radar.png",
            "/files/#{task.id}/%2e%2e/radar.png",
            "etc/hostname",
            "missing.png"
          ] do
        assert {:error, _} = Images.read_source(source, scope, limits())
      end
    end

    test "a hard link, or a session ID not as the server writes it, is refused", %{task: task} do
      outside = Path.join(Path.dirname(Joseph.Paths.get(:files)), "joseph-hard-image")
      File.mkdir_p!(outside)

      File.write!(
        Path.join(outside, "secret.png"),
        File.read!(Path.join(Files.dir(task.id), "radar.png"))
      )

      on_exit(fn -> File.rm_rf!(outside) end)
      File.ln!(Path.join(outside, "secret.png"), Path.join(Files.dir(task.id), "leak.png"))

      assert {:error, text} = Images.read_source("/files/#{task.id}/leak.png", :any, limits())
      assert text =~ "no such file"

      assert {:error, _} =
               Images.read_source("/files/#{String.upcase(task.id)}/radar.png", :any, limits())
    end

    test "a file over the limit is refused before it is read", %{task: task} do
      Application.put_env(:joseph, :widgets, max_image_bytes: 10)
      assert {:error, text} = Images.read_source("radar.png", {:task, task.id}, Widgets.limits())
      assert text =~ "over the limit of 10"
    end

    test "how many images there would be is counted from the names, before any is read",
         %{task: task} do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph")
      Application.put_env(:joseph, :widgets, max_images: 2)

      # Every name points at a file that is not there: were any read, the
      # answer would be that file's problem.
      missing = "/files/#{task.id}/missing.png"

      assert {:error, {:limit, text}} =
               Widgets.set_data("radar", %{},
                 images: %{"a.png" => missing, "b.png" => missing, "c.png" => missing}
               )

      assert text =~ "3 images of 2"
    end

    test "reading stops at the first picture the widget has no room for", %{task: task} do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph")
      big = png(64, 64, &{rem(&1 * 37 + &2, 256), rem(&2 * 11, 256), 7}, compress: :none)
      File.write!(Path.join(Files.dir(task.id), "big.png"), big)
      Application.put_env(:joseph, :widgets, max_widget_bytes: 2 * byte_size(big) + 4_000)
      source = "/files/#{task.id}/big.png"

      # Three names for one file, then one that is not there, which is
      # never reached: the third read finds no room left.
      assert {:error, {:limit, text}} =
               Widgets.set_data("radar", %{},
                 images: %{
                   "a.png" => source,
                   "b.png" => source,
                   "c.png" => source,
                   "z.png" => "/files/#{task.id}/missing.png"
                 }
               )

      assert text =~ "radar would be over its limit"
      assert {:ok, %{images: images}} = Widgets.get("radar")
      assert images == %{}
    end

    test "an address with a user name, a query or a fragment is refused", %{task: task} do
      scope = {:task, task.id}
      base = Files.url(task.id, "radar.png")
      %URI{} = uri = URI.parse(base)
      with_user = URI.to_string(%{uri | userinfo: "joseph:hunter2"})

      for source <- [
            base <> "?token=abc",
            base <> "#part",
            "/files/#{task.id}/radar.png?x=1",
            "radar.png?x=1",
            "radar.png#x",
            with_user
          ] do
        assert {:error, text} = Images.read_source(source, scope, limits()), source
        assert text =~ "query"
      end

      assert {:ok, _} = Images.read_source(base, scope, limits())
    end

    test "a source that looks like a secret is refused, so no log keeps it", %{task: task} do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph")
      name = "password=hunter2hunter2.png"
      File.write!(Path.join(Files.dir(task.id), name), png(2, 2))

      assert {:error, :secret} =
               Widgets.set_data("radar", %{}, images: %{"a.png" => "/files/#{task.id}/#{name}"})

      # An ordinary address is not taken for one.
      assert {:ok, _} =
               Widgets.set_data("radar", %{},
                 images: %{"a.png" => Files.url(task.id, "radar.png")}
               )
    end

    test "a FIFO swapped in before the open is refused without holding the reader",
         %{task: task} do
      swap = fn path ->
        File.rm!(path)
        {_, 0} = System.cmd("mkfifo", [path])
      end

      {time, result} =
        :timer.tc(fn ->
          Images.read_source("radar.png", {:task, task.id}, limits(),
            before_open: swap,
            open_timeout: 200,
            timeout: 4_000
          )
        end)

      # The helper's open waits on the FIFO; the reader gives it up after
      # its open_timeout, having opened nothing itself.
      assert {:error, text} = result
      assert text =~ "no such file"
      assert time < 2_000_000
    end

    test "an open that never returns costs the reader only its time limit", %{task: task} do
      stuck = fn _path -> Process.sleep(:infinity) end

      {time, result} =
        :timer.tc(fn ->
          Images.read_source("radar.png", {:task, task.id}, limits(),
            before_open: stuck,
            open_timeout: 60_000,
            timeout: 300
          )
        end)

      assert {:error, "the file could not be read in time"} = result
      assert time < 2_000_000
    end

    test "set_data copies the file named into the widget", %{task: task, dir: dir} do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph")

      assert {:ok, _} =
               Widgets.set_data("radar", %{"radar" => "radar.png"},
                 images: %{"radar.png" => "/files/#{task.id}/radar.png"}
               )

      assert File.read!(Path.join(dir, "radar/images/radar.png")) == png(4, 4)
      # The widget keeps its copy when the task's files go.
      Files.remove(task.id)
      assert {:ok, _bytes, _meta} = Widgets.image("radar", "radar.png")
    end
  end

  describe "real images and their frames" do
    test "real JPEG, WebP, GIF and PNG files pass, with their sizes" do
      for name <- files() do
        bytes = file(name)
        assert {:ok, meta} = Images.check(name, bytes, limits()), name
        assert {meta["width"], meta["height"]} == {12, 8}, name
      end

      assert {:ok, 2} = Images.frames("image/gif", file("animated.gif"), 12, 8)
      assert {:ok, 2} = Images.frames("image/webp", file("animated.webp"), 12, 8)
    end

    test "a GIF frame outside the canvas is refused, a large first frame most of all" do
      assert {:error, text} =
               Images.check(
                 "a.gif",
                 gif_frames(10, 10, [{0, 0, 10, 10}, {5, 5, 10, 10}]),
                 limits()
               )

      assert text =~ "outside its canvas"

      # A canvas of one pixel, which some browsers grow to fit the frame.
      assert {:error, _} =
               Images.check("a.gif", gif_frames(1, 1, [{0, 0, 60_000, 60_000}]), limits())
    end

    test "an animated WebP frame outside the canvas is refused" do
      # The second ANMF chunk is at byte 136 of the file, its payload 8
      # bytes on, starting with its X offset in units of two pixels.
      <<head::binary-size(144), _x::binary-3, rest::binary>> = file("animated.webp")
      assert {:ok, _} = Images.check("a.webp", head <> <<0::little-24>> <> rest, limits())

      assert {:error, text} = Images.check("a.webp", head <> <<4::little-24>> <> rest, limits())
      assert text =~ "outside its canvas"
    end

    test "an extended WebP whose bitstream is larger than its canvas is refused" do
      canvas = "VP8X" <> <<10::little-32, 0, 0::24, 9::little-24, 9::little-24>>

      big =
        webp(5000, 5000, :lossless)
        |> binary_part(12, byte_size(webp(5000, 5000, :lossless)) - 12)

      assert {:error, text} = Images.check("a.webp", riff(canvas <> big), limits())
      assert text =~ "outside its canvas"
    end

    test "a GIF cut short, or with too many frames, is refused" do
      whole = gif(4, 4)
      assert {:ok, _} = Images.check("a.gif", whole, limits())

      assert {:error, text} =
               Images.check("a.gif", binary_part(whole, 0, byte_size(whole) - 1), limits())

      assert text =~ "cut short"

      many = gif_frames(4, 4, List.duplicate({0, 0, 4, 4}, 1001))
      assert {:error, text} = Images.check("a.gif", many, limits())
      assert text =~ "more than 1000 frames"
    end
  end

  @charted %{
    "title" => "Rain",
    "data" => %{"values" => %{"radar" => "string"}, "series" => %{"rain" => %{"unit" => "mm"}}},
    "body" => %{
      "type" => "stack",
      "children" => [
        %{"type" => "image", "source" => %{"$value" => "radar"}, "alt" => "Rain radar"},
        %{"type" => "sparkline", "series" => %{"$series" => "rain"}}
      ]
    }
  }

  describe "writing a widget's files together" do
    setup %{dir: dir} do
      {:ok, _} = Widgets.create("rain", @charted, by: "joseph")

      {:ok, _} =
        Widgets.set_data("rain", %{},
          series: %{"rain" => [%{"t" => "2026-12-01T00:00:00Z", "v" => 1}]},
          images: %{"old.png" => {:bytes, png(2, 2)}}
        )

      folder = Path.join(dir, "rain")
      on_exit(fn -> File.chmod(Path.join(folder, "images"), 0o700) end)
      %{folder: folder, csv: File.read!(Path.join(folder, "series/rain.csv"))}
    end

    defp names(folder) do
      for sub <- ["", "series", "images"],
          {:ok, names} <- [File.ls(Path.join(folder, sub))],
          name <- names,
          do: Path.join(sub, name)
    end

    test "a write that fails part way puts back every file", %{folder: folder, csv: csv} do
      data = File.read!(Path.join(folder, "data.json"))

      # The last picture cannot be put in place, a folder being in its way,
      # after the series and the other picture are; data.json, which could
      # be read, is never reached.
      File.mkdir_p!(Path.join(folder, "images/zz.png/held"))
      before = names(folder) |> Enum.sort()

      assert {:error, {:file, "rain/images/zz.png", _reason}} =
               Widgets.set_data("rain", %{"radar" => "zz.png"},
                 series: %{"rain" => [%{"t" => "2026-12-02T00:00:00Z", "v" => 2}]},
                 images: %{"old.png" => {:bytes, png(4, 4)}, "zz.png" => {:bytes, png(3, 3)}}
               )

      assert File.read!(Path.join(folder, "series/rain.csv")) == csv
      assert File.read!(Path.join(folder, "images/old.png")) == png(2, 2)
      assert File.stat!(Path.join(folder, "images/old.png")).links == 1
      assert File.read!(Path.join(folder, "data.json")) == data
      assert names(folder) |> Enum.sort() == before

      assert {:ok, %{values: values, images: images, problems: []}} = Widgets.get("rain")
      refute Map.has_key?(values, "radar")
      assert Map.keys(images) == ["old.png"]
    end

    test "a picture that cannot be removed fails the write and stays described",
         %{folder: folder} do
      images = Path.join(folder, "images")
      File.chmod!(images, 0o500)

      # Running as root, the folder stays writable and there is nothing to test.
      if match?({:error, _}, File.write(Path.join(images, "probe"), "")) do
        assert {:error, {:file, _path, _reason}} =
                 Widgets.set_data("rain", %{}, images: %{"old.png" => nil})

        assert {:ok, %{images: %{"old.png" => _}}} = Widgets.get("rain")
        assert File.exists?(Path.join(images, "old.png"))
      end
    end

    test "removing points checks every size before a series is written", %{
      folder: folder,
      csv: csv
    } do
      size = byte_size(File.read!(Path.join(folder, "data.json")))
      Application.put_env(:joseph, :widgets, max_data_bytes: size + 10)

      # Emptying the series takes its entry out of data.json's series, so
      # who removed it has to add more than that takes away.
      assert {:error, {:limit, text}} =
               Widgets.remove_data("rain", [], ["rain"], by: String.duplicate("x", 300))

      assert text =~ "data.json"
      assert File.read!(Path.join(folder, "series/rain.csv")) == csv
    end

    test "files left behind are swept, and what cannot be swept counts", %{folder: folder} do
      File.write!(Path.join(folder, "images/.old.png.abcdefgh.old"), "left behind")
      File.write!(Path.join(folder, "images/stray.png"), png(2, 2))
      File.write!(Path.join(folder, "series/gone.csv"), "t,v\n")

      assert {:ok, _} = Widgets.set_data("rain", %{"radar" => "old.png"})

      refute File.exists?(Path.join(folder, "images/.old.png.abcdefgh.old"))
      refute File.exists?(Path.join(folder, "images/stray.png"))
      refute File.exists?(Path.join(folder, "series/gone.csv"))
      assert File.exists?(Path.join(folder, "images/old.png"))

      # A folder of the user's own is left, and counts towards the limit.
      File.mkdir_p!(Path.join(folder, "mine"))
      File.write!(Path.join(folder, "mine/big.bin"), :binary.copy("x", 6_000))
      Application.put_env(:joseph, :widgets, max_widget_bytes: 5_000)

      assert {:error, {:limit, text}} = Widgets.set_data("rain", %{"radar" => "old.png"})
      assert text =~ "rain would be"
      assert File.exists?(Path.join(folder, "mine/big.bin"))
    end
  end

  describe "secrets in files changed by hand" do
    setup %{dir: dir} do
      {:ok, _} = Widgets.create("radar", @radar, by: "joseph", notes: "Kept by Joseph.")
      {:ok, _} = Widgets.set_data("radar", %{"radar" => "radar.png", "count" => 3}, error: "late")
      %{folder: Path.join(dir, "radar")}
    end

    defp edit(path, from, to) do
      text = File.read!(path)
      assert text =~ from
      File.write!(path, String.replace(text, from, to))
    end

    test "a caption, alt text or notes holding a secret withhold the widget", %{folder: folder} do
      for {from, to} <- [
            {"Darker is heavier", "password: hunter2hunter2"},
            {"Rain radar map of the region", "token: hunter2hunter2"},
            {"Kept by Joseph.", "Notes. password: hunter2hunter2"}
          ] do
        path = Path.join(folder, "widget.md")
        original = File.read!(path)
        edit(path, from, to)

        assert {:ok, %{spec: nil, problems: problems}} = Widgets.get("radar")
        assert [%{path: "widget.md", message: message}] = problems
        assert message =~ "password, token or key"
        refute inspect(problems) =~ "hunter2"
        refute Widgets.index_for_prompt() =~ "hunter2"

        File.write!(path, original)
        assert {:ok, %{spec: %{}}} = Widgets.get("radar")
      end
    end

    test "a value or the card's message holding a secret is left out and named",
         %{folder: folder} do
      path = Path.join(folder, "data.json")
      edit(path, ~s("radar.png"), ~s("password: hunter2hunter2"))
      edit(path, ~s("late"), ~s("api_key=hunter2hunter2"))

      assert {:ok, widget} = Widgets.get("radar")
      assert widget.values == %{"count" => 3}
      assert widget.error == nil
      paths = Enum.map(widget.problems, & &1.path)
      assert "data.json/values/radar" in paths
      assert "data.json/error" in paths
      refute inspect(widget) =~ "hunter2"
    end
  end

  describe "alt text and captions" do
    @bound %{
      "title" => "Radar",
      "data" => %{"values" => %{"radar" => "string", "words" => "string", "note" => "string"}},
      "body" => %{
        "type" => "image",
        "source" => %{"$value" => "radar"},
        "alt" => %{"$value" => "words"},
        "caption" => %{"$value" => "note"}
      }
    }

    test "alt text of only spaces is refused" do
      assert {:error, [%{path: "/body/alt", message: message}]} =
               Spec.validate(put_in(@radar, ["body", "alt"], "   "))

      assert message =~ "only spaces"
    end

    test "a value bound to alt or a caption is held to a line of 200 characters" do
      {:ok, _} = Widgets.create("radar", @bound, by: "joseph")

      for {values, path} <- [
            {%{"words" => "two\nlines"}, "/values/words"},
            {%{"words" => String.duplicate("a", 201)}, "/values/words"},
            {%{"words" => "   "}, "/values/words"},
            {%{"note" => String.duplicate("b", 201)}, "/values/note"}
          ] do
        assert {:error, {:invalid_data, [%{path: ^path}]}} = Widgets.set_data("radar", values)
      end

      assert {:ok, _} =
               Widgets.set_data("radar", %{"words" => "Rain over the hills", "note" => "  "})
    end

    # U+200B, U+FEFF, U+2800, U+3164, U+FFA0 and U+034F show nothing.
    @invisible ["\u200B", "\uFEFF", "\u2800", "\u3164", "\uFFA0", " \u034F\u200B "]

    test "alt text that shows nothing is refused, in the spec and from a value" do
      for alt <- @invisible do
        assert {:error, [%{path: "/body/alt", message: message}]} =
                 Spec.validate(put_in(@radar, ["body", "alt"], alt))

        assert message =~ "invisible"
        assert Spec.blank?(alt)
      end

      {:ok, _} = Widgets.create("radar", @bound, by: "joseph")

      for words <- ["" | @invisible] do
        assert {:error, {:invalid_data, [%{path: "/values/words", message: message}]}} =
                 Widgets.set_data("radar", %{"words" => words})

        assert message =~ "blank"
      end

      refute Spec.blank?("Rain\u200B radar")
    end

    test "the Unicode line and paragraph separators and C1 controls are line breaks" do
      for break <- ["\u2028", "\u2029", "\u0085", "\u009B"] do
        assert {:error, [%{path: "/body/alt"}]} =
                 Spec.validate(put_in(@radar, ["body", "alt"], "Rain#{break}radar"))

        assert {:error, [%{path: "/title"}]} =
                 Spec.validate(put_in(@radar, ["title"], "Rain#{break}radar"))
      end

      {:ok, _} = Widgets.create("radar", @bound, by: "joseph")

      for break <- ["\u2028", "\u2029"], field <- ["words", "note"] do
        assert {:error, {:invalid_data, [%{path: "/values/" <> ^field}]}} =
                 Widgets.set_data("radar", %{field => "two#{break}lines"})
      end

      # The schema says so too.
      pattern =
        Spec.json_schema()["properties"]["title"]["pattern"]
        |> String.replace(~r/\\u([0-9A-F]{4})/, "\\x{\\1}")
        |> Regex.compile!("u")

      refute Regex.match?(pattern, "Rain\u2028radar")
      assert Regex.match?(pattern, "Rain radar")
    end
  end
end
