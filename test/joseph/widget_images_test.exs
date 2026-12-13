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
      {:ok, _} = Widgets.set_data("radar", %{}, images: %{"a.png" => {:bytes, png(2, 2)}})
      path = Path.join(dir, "radar/images/a.png")

      # The same size, so data.json still matches, but not a PNG.
      File.write!(path, String.duplicate("<", byte_size(png(2, 2))))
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
end
