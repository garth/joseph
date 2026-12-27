defmodule Joseph.WidgetReadWhileWrittenTest do
  @moduledoc """
  A widget is read outside the widgets' lock, by the cards, `get_widget`
  and a served picture, so a read can come as a write replaces a file.
  The file opened is then no longer the one at that place and is refused,
  although the file there is whole (review of PR #161, finding 1). Such a
  read is made once more.
  """

  use Joseph.DataCase

  import Joseph.ImageFixtures

  alias Joseph.Widgets

  @hook {Joseph.Widgets, :before_open}

  @spec_ %{
    "title" => "Rain radar",
    "data" => %{
      "values" => %{"radar" => "string"},
      "series" => %{"w" => %{"unit" => "kg"}}
    },
    "body" => %{
      "type" => "image",
      "source" => %{"$value" => "radar"},
      "alt" => "Rain radar map of the region"
    }
  }

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-rewrite-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("p", @spec_, by: "joseph")

    {:ok, _} =
      Widgets.set_data("p", %{"radar" => "radar.png"},
        series: %{"w" => [%{"t" => "2026-12-01T00:00:00Z", "v" => 1}]},
        images: %{"radar.png" => {:bytes, png(2, 2)}}
      )

    :ok
  end

  # The file whose path ends with `suffix` cannot be opened the first
  # `times` times it is read, though it is whole and in its place, which
  # is what a reader sees of a file replaced between its open and its
  # check. The moment itself cannot be arranged from a test, so the file's
  # mode stands in for it.
  defp unopened(suffix, times) do
    left = :counters.new(1, [])
    :counters.put(left, 1, times)

    Process.put(@hook, fn path ->
      if String.ends_with?(path, suffix) do
        File.chmod!(path, if(:counters.get(left, 1) > 0, do: 0o000, else: 0o600))
        :counters.sub(left, 1, 1)
      end
    end)
  end

  test "a data file or a series file refused as it is replaced is read once more" do
    for suffix <- ["/p/data.json", "/p/series/w.csv"] do
      unopened(suffix, 1)
      assert {:ok, widget} = Widgets.get("p")
      assert widget.data_problem == nil and widget.problems == []
      assert widget.values == %{"radar" => "radar.png"}
      assert [_point] = widget.series["w"]
    end
  end

  test "a picture refused as it is replaced is read once more" do
    unopened("/p/images/radar.png", 1)
    assert {:ok, bytes, %{"type" => "image/png"}} = Widgets.image("p", "radar.png")
    assert bytes == png(2, 2)
  end

  test "a data file that cannot be opened twice running is given up" do
    unopened("/p/data.json", 2)
    assert {:ok, %{data_problem: "the file cannot be opened"}} = Widgets.get("p")
  end

  # In a test of its own: with data.json unreadable the picture is never
  # tried, and the answer is `:error` whatever the picture does.
  test "a picture that cannot be opened time after time is given up" do
    assert {:ok, _bytes, _meta} = Widgets.image("p", "radar.png")

    unopened("/p/images/radar.png", 100)
    assert Widgets.image("p", "radar.png") == :error
  end

  # A write puts another picture in place the first time the file whose
  # path ends with `suffix` is opened: after the reader has data.json, and
  # before it has the picture.
  defp replaced(suffix) do
    left = :counters.new(1, [])
    :counters.put(left, 1, 1)

    Process.put(@hook, fn path ->
      if String.ends_with?(path, suffix) and :counters.get(left, 1) > 0 do
        :counters.sub(left, 1, 1)
        hook = Process.delete(@hook)
        {:ok, _} = Widgets.set_data("p", %{}, images: %{"radar.png" => {:bytes, png(40, 30)}})
        Process.put(@hook, hook)
      end
    end)
  end

  test "a picture replaced after its description was read is read with the new one" do
    refute byte_size(png(40, 30)) == byte_size(png(2, 2))

    replaced("/p/images/radar.png")
    assert {:ok, bytes, %{"width" => 40}} = Widgets.image("p", "radar.png")
    assert bytes == png(40, 30)
  end

  # Second review of PR #272, finding 5: the second look at a widget whose
  # picture does not match was kept even when it had read less than the
  # first. Here the picture is gone for good, and data.json opens only the
  # first time.
  test "a second look that reads less than the first does not replace it" do
    folder = Application.get_env(:joseph, :vault_folders)[:widgets]
    File.rm!(Path.join(folder, "p/images/radar.png"))

    opened = :counters.new(1, [])

    Process.put(@hook, fn path ->
      if String.ends_with?(path, "/p/data.json") do
        File.chmod!(path, if(:counters.get(opened, 1) == 0, do: 0o600, else: 0o000))
        :counters.add(opened, 1, 1)
      end
    end)

    assert {:ok, widget} = Widgets.get("p")
    assert :counters.get(opened, 1) > 1
    assert widget.data_problem == nil
    assert widget.values == %{"radar" => "radar.png"}
    assert [_point] = widget.series["w"]
    assert [%{path: "images/radar.png"}] = widget.problems
  end

  test "a widget whose picture is replaced as it is read has no problem" do
    replaced("/p/series/w.csv")
    assert {:ok, widget} = Widgets.get("p")
    assert widget.problems == []
    assert %{"width" => 40} = widget.images["radar.png"]
  end
end
