defmodule Joseph.WidgetBudgetsTest do
  @moduledoc """
  The time limits that keep one widget write from holding the widgets'
  lock for long, so that Joseph's own writes, inside the 15 seconds of
  `Joseph.Sessions.while_open/2`, get their turn: a file is read within
  2 seconds, one widget's files within 3, every read made under the lock
  for one write within 4, and a write waits at most 4 seconds for the
  lock. And the index, which is written under the lock within what is
  left, never loses a widget because its file was slow to read.
  """

  use Joseph.DataCase

  alias Joseph.MCP.WidgetTools
  alias Joseph.Widgets

  @hook {Joseph.Widgets, :before_open}
  @late "the file could not be read in time"

  @spec_ %{
    "title" => "Weight",
    "data" => %{
      "values" => %{"run" => "string"},
      "series" => %{"a" => %{"unit" => "kg"}, "b" => %{"unit" => "kg"}, "c" => %{"unit" => "kg"}}
    },
    "body" => %{"type" => "sparkline", "series" => %{"$series" => "a"}}
  }

  @other %{
    "title" => "Other",
    "data" => %{"values" => %{"n" => "number"}},
    "body" => %{"type" => "stat", "value" => %{"$value" => "n"}}
  }

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-budgets-#{System.unique_integer([:positive])}")
    dir = Path.join(root, "widgets")
    Application.put_env(:joseph, :vault_folders, widgets: dir)
    Application.put_env(:joseph, :widgets, write_interval: 0)

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      :persistent_term.erase({Joseph.Widgets, :index_stale})
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("p", @spec_, by: "joseph")
    point = [%{"t" => "2026-12-01T00:00:00Z", "v" => 1}]

    {:ok, _} =
      Widgets.set_data("p", %{"run" => "a"}, series: %{"a" => point, "b" => point, "c" => point})

    {:ok, _} = Widgets.create("other", @other, by: "joseph")

    %{dir: dir, index: Path.join(dir, "WIDGETS.md")}
  end

  # Opening a file whose path ends with one of `suffixes` waits far longer
  # than any read may take.
  defp slow(suffixes) do
    Process.put(@hook, fn path ->
      if String.ends_with?(path, suffixes), do: Process.sleep(10_000)
    end)
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  describe "reads" do
    test "a file is read within 2 seconds" do
      slow(["/p/widget.md"])
      {elapsed, result} = timed(fn -> Widgets.get("p") end)

      assert {:ok, %{spec_problem: :unreadable, problems: [%{message: @late}]}} = result
      assert elapsed in 1_900..2_600
    end

    test "a widget's files are read within 3 seconds in all, and the next read has its own" do
      slow(["/series/a.csv", "/series/b.csv", "/series/c.csv"])
      {elapsed, result} = timed(fn -> Widgets.get("p") end)

      # 2 seconds for the first series, the 1 left for the second, none
      # for the third.
      assert {:ok, widget} = result
      assert widget.series_problems == %{"a" => @late, "b" => @late, "c" => @late}
      assert elapsed in 2_900..3_600

      # The budget was that read's alone.
      assert Process.get({Joseph.Widgets, :read_deadline}) == nil
      {again, {:ok, _}} = timed(fn -> Widgets.get("p") end)
      assert again in 2_900..3_600
    end

    test "every read under the lock for one write shares 4 seconds, and the index waits",
         %{index: index} do
      before = File.read!(index)
      assert before =~ "- [Weight](p/widget.md)"
      assert before =~ "- [Other](other/widget.md)"

      # Reading p takes its 3 seconds; the index then has the 1 left, in
      # which other's widget.md is not read, and none for the old index.
      slow(["/series/a.csv", "/series/b.csv", "/series/c.csv", "/other/widget.md"])
      spec = Map.put(@spec_, "title", "Weight again")
      {elapsed, result} = timed(fn -> Widgets.update("p", spec) end)

      assert {:ok, %{version: 2}} = result
      assert elapsed in 3_800..4_800

      # Left as it was, rather than written without other.
      assert File.read!(index) == before

      Process.delete(@hook)
      assert :ok = Widgets.retry_index()
      assert File.read!(index) =~ "- [Weight again](p/widget.md)"
      assert File.read!(index) =~ "- [Other](other/widget.md)"
      assert Widgets.retry_index() == :not_needed
    end

    test "a widget whose widget.md is slow keeps its line in the index", %{index: index} do
      slow(["/other/widget.md"])
      {elapsed, result} = timed(fn -> Widgets.create("third", @other, by: "joseph") end)

      assert {:ok, _} = result
      assert elapsed in 1_900..2_800
      text = File.read!(index)
      assert text =~ "- [Weight](p/widget.md)"
      assert text =~ "- [Other](other/widget.md)"
      assert text =~ "- [Other](third/widget.md)"

      # And is read again once it can be.
      Process.delete(@hook)
      assert :ok = Widgets.retry_index()
      assert Widgets.retry_index() == :not_needed
    end
  end

  describe "the lock" do
    test "a write waits for its turn no longer than it may, and changes nothing", %{dir: dir} do
      Application.put_env(:joseph, :widgets, write_interval: 0, lock_wait: 300)
      me = self()

      holder =
        spawn(fn ->
          Widgets.exclusive(fn ->
            send(me, :holding)

            receive do
              :let_go -> :ok
            end
          end)
        end)

      assert_receive :holding
      data = File.read!(Path.join(dir, "p/data.json"))
      {elapsed, result} = timed(fn -> Widgets.set_data("p", %{"run" => "b"}) end)

      assert result == {:error, :busy}
      assert elapsed in 300..900
      assert File.read!(Path.join(dir, "p/data.json")) == data
      assert WidgetTools.message(:busy) =~ "busy"

      send(holder, :let_go)
      assert {:ok, %{values: %{"run" => "b"}}} = Widgets.set_data("p", %{"run" => "b"})
    end
  end
end
