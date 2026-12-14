defmodule Joseph.WidgetSeriesUnreadableTest do
  @moduledoc """
  A series file that is there but cannot be read is never taken for an
  empty one: no write puts only its own points in its place, takes points
  out of what is not known, or drops it with a change of spec unasked.
  Each way a file can fail to be read is tried with each write.
  """

  use Joseph.DataCase

  alias Joseph.MCP.WidgetTools
  alias Joseph.Widgets

  @spec_ %{
    "title" => "Weight",
    "data" => %{
      "values" => %{"run" => "string"},
      "series" => %{"w" => %{"unit" => "kg"}, "x" => %{"unit" => "kg"}}
    },
    "body" => %{"type" => "sparkline", "series" => %{"$series" => "w"}}
  }

  @points [
    %{"t" => "2026-12-01T00:00:00Z", "v" => 1},
    %{"t" => "2026-12-02T00:00:00Z", "v" => 2},
    %{"t" => "2026-12-03T00:00:00Z", "v" => 3}
  ]

  @hook {Joseph.Widgets, :before_open}

  setup context do
    root =
      Path.join(System.tmp_dir!(), "joseph-seriesbad-#{System.unique_integer([:positive])}")

    dir = Path.join(root, "widgets")
    Application.put_env(:joseph, :vault_folders, widgets: dir)
    Application.put_env(:joseph, :widgets, write_interval: 0)

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("p", @spec_, by: "joseph")

    {:ok, _} =
      Widgets.set_data("p", %{"run" => "a"},
        series: %{"w" => @points, "x" => [%{"t" => "2026-12-01T00:00:00Z", "v" => 9}]}
      )

    path = Path.join(dir, "p/series/w.csv")
    break(context[:trigger], path, root)
    on_exit(fn -> File.chmod(path, 0o600) end)

    %{dir: dir, root: root, path: path, before: stamp(path)}
  end

  # Makes the file of the series `w` one that cannot be read.
  defp break(nil, _path, _root), do: :ok

  defp break(:second_name, path, root), do: File.ln!(path, Path.join(root, "elsewhere.csv"))

  defp break(:not_utf8, path, _root),
    do: File.write!(path, File.read!(path) <> <<0xFF, 0xFE>> <> "\n")

  defp break(:open_fails, path, _root), do: File.chmod!(path, 0o000)

  defp break(:too_large, path, _root) do
    Application.put_env(:joseph, :widgets,
      write_interval: 0,
      max_series_bytes: byte_size(File.read!(path)) - 1
    )
  end

  # Opening the file waits longer than a read may take.
  defp break(:timeout, _path, _root) do
    Process.put(@hook, fn opened ->
      if String.ends_with?(opened, "/series/w.csv"), do: Process.sleep(2_500)
    end)
  end

  # What shows that a file was not written over or removed: the same file,
  # of the same size and time, under the same name.
  defp stamp(path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> {stat.inode, stat.size, stat.mtime}
      {:error, reason} -> reason
    end
  end

  @append %{"w" => [%{"t" => "2026-12-04T00:00:00Z", "v" => 4}]}

  for trigger <- [:second_name, :not_utf8, :open_fails, :timeout, :too_large] do
    describe "a series file that cannot be read (#{trigger})" do
      @describetag trigger: trigger

      test "is named, and shown with no points" do
        assert {:ok, widget} = Widgets.get("p")
        assert Map.keys(widget.series_problems) == ["w"]
        assert widget.series["w"] == []
        assert Enum.any?(widget.problems, &(&1.path == "series/w.csv"))
        assert length(widget.series["x"]) == 1
      end

      test "refuses an append to it, and is left as it was", %{path: path, before: before} do
        assert {:error, {:unreadable_series, "p", "w", _why}} =
                 Widgets.append_data("p", %{}, @append)

        assert stamp(path) == before
      end

      test "refuses a set_data that replaces it", %{path: path, before: before} do
        assert {:error, {:unreadable_series, "p", "w", _why}} =
                 Widgets.set_data("p", %{"run" => "b"}, series: @append)

        assert stamp(path) == before
        assert {:ok, %{values: %{"run" => "a"}}} = Widgets.get("p")
      end

      test "refuses a range taken out of it", %{path: path, before: before} do
        cut = %{"name" => "w", "from" => "2026-12-03T00:00:00Z", "to" => "2026-12-03T00:00:00Z"}

        assert {:error, {:unreadable_series, "p", "w", _why}} =
                 Widgets.remove_data("p", [], [cut])

        assert stamp(path) == before
      end

      test "refuses a spec that drops it without drop_data", %{path: path, before: before} do
        spec = put_in(@spec_, ["data", "series"], %{"x" => %{"unit" => "kg"}})
        spec = put_in(spec, ["body", "series"], %{"$series" => "x"})

        assert {:error, {:drops_data, ["w"]}} = Widgets.update("p", spec)
        assert stamp(path) == before

        assert {:ok, _} = Widgets.update("p", spec, drop_data: true)
        assert stamp(path) == :enoent
      end

      test "lets a write that leaves it alone through", %{path: path, before: before} do
        assert {:ok, _} = Widgets.set_data("p", %{"run" => "b"})

        assert {:ok, _} =
                 Widgets.append_data("p", %{}, %{
                   "x" => [%{"t" => "2026-12-02T00:00:00Z", "v" => 8}]
                 })

        assert stamp(path) == before
        assert {:ok, %{values: %{"run" => "b"}, series: %{"x" => [_, _]}}} = Widgets.get("p")
      end

      test "is emptied whole when that is asked for, keeping nothing of it", %{path: path} do
        assert {:ok, _} = Widgets.remove_data("p", [], ["w"])
        assert stamp(path) == :enoent
      end
    end
  end

  describe "the words Joseph is given" do
    test "say what was refused and how to start the series again" do
      text = WidgetTools.message({:unreadable_series, "p", "w", "the file is not UTF-8 text"})
      assert text =~ "unreadable_series"
      assert text =~ "series w of p"
      assert text =~ "remove_widget_data"
    end
  end

  describe "a readable series" do
    test "is written as before", %{path: path} do
      assert {:ok, _} = Widgets.append_data("p", %{}, @append)
      assert File.read!(path) =~ "2026-12-04T00:00:00Z,4"
      assert File.read!(path) =~ "2026-12-01T00:00:00Z,1"
    end
  end
end
