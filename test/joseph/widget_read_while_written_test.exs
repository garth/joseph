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

  test "a file that cannot be opened twice running is given up" do
    unopened("/p/data.json", 2)
    assert {:ok, %{data_problem: "the file cannot be opened"}} = Widgets.get("p")

    unopened("/p/images/radar.png", 2)
    assert Widgets.image("p", "radar.png") == :error
  end
end
