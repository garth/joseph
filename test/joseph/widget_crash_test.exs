defmodule Joseph.WidgetCrashTest do
  # A crash part way through `Joseph.Vault.commit/2` leaves a widget's
  # files half changed, with the copies the commit kept beside them. The
  # sweep before the next write must put the pictures back in step with
  # data.json, which describes each by its size and SHA-256, and never
  # delete the only copy that matches it.
  use Joseph.DataCase

  import Joseph.ImageFixtures

  alias Joseph.{Vault, Widgets}
  alias Joseph.Widgets.Images

  @rain %{
    "title" => "Rain",
    "data" => %{
      "values" => %{"radar" => "string", "run" => "string"},
      "series" => %{"rain" => %{"unit" => "mm"}}
    },
    "body" => %{
      "type" => "stack",
      "children" => [
        %{"type" => "image", "source" => %{"$value" => "radar"}, "alt" => "Rain radar"},
        %{"type" => "sparkline", "series" => %{"$series" => "rain"}}
      ]
    }
  }

  @step {Joseph.Vault, :step}

  setup do
    root =
      Path.join(System.tmp_dir!(), "joseph-widgetcrash-#{System.unique_integer([:positive])}")

    dir = Path.join(root, "widgets")
    Application.put_env(:joseph, :vault_folders, widgets: dir)
    Application.put_env(:joseph, :widgets, write_interval: 0)

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("rain", @rain, by: "joseph")

    {:ok, _} =
      Widgets.set_data("rain", %{"radar" => "old.png", "run" => "before"},
        series: %{"rain" => [%{"t" => "2026-12-01T00:00:00Z", "v" => 1}]},
        images: %{"old.png" => {:bytes, png(2, 2)}, "gone.png" => {:bytes, png(5, 5)}}
      )

    %{dir: dir, root: root, folder: Path.join(dir, "rain")}
  end

  # The write that crashes: it replaces a picture, adds one, removes one,
  # replaces the series and data.json.
  defp crashing_write do
    Widgets.set_data("rain", %{"radar" => "old.png", "run" => "after"},
      series: %{"rain" => [%{"t" => "2026-12-02T00:00:00Z", "v" => 2}]},
      images: %{
        "old.png" => {:bytes, png(4, 4)},
        "new.png" => {:bytes, png(3, 3)},
        "gone.png" => nil
      }
    )
  end

  defp names(folder) do
    for sub <- ["", "series", "images"],
        {:ok, names} <- [File.ls(Path.join(folder, sub))],
        name <- names,
        do: Path.join(sub, name)
  end

  defp leftovers(folder),
    do: Enum.filter(names(folder), &Vault.leftover?(Path.basename(&1)))

  # The steps of the write, as `Joseph.Vault.commit/2` makes them.
  defp steps(folder, root) do
    snapshot = Path.join(root, "snapshot")
    File.cp_r!(folder, snapshot)
    me = self()
    Process.put(@step, fn step -> send(me, {:step, step}) end)

    try do
      {:ok, _} = crashing_write()
    after
      Process.delete(@step)
    end

    File.rm_rf!(folder)
    File.cp_r!(snapshot, folder)
    File.rm_rf!(snapshot)
    collect([])
  end

  defp collect(acc) do
    receive do
      {:step, step} -> collect([step | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Runs the write and stops it at its `n`th step, as a crash would: no
  # undo and no clean-up runs.
  defp crash_at(n) do
    counter = :counters.new(1, [])

    Process.put(@step, fn step ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == n, do: throw({:crash, step})
    end)

    try do
      crashing_write()
      flunk("the write did not reach step #{n}")
    catch
      :throw, {:crash, step} -> step
    after
      Process.delete(@step)
    end
  end

  # The widget as a reader sees it, which must be all the old write or
  # all the new one as far as data.json and its pictures go, with every
  # picture it describes served.
  defp assert_consistent(folder, label) do
    assert {:ok, widget} = Widgets.get("rain")
    assert widget.problems == [], "#{label}: #{inspect(widget.problems)}"

    for {name, _meta} <- widget.images do
      assert {:ok, _bytes, _meta} = Widgets.image("rain", name),
             "#{label}: #{name} is described but not served"
    end

    expected =
      case widget.values["run"] do
        "after" -> %{"old.png" => png(4, 4), "new.png" => png(3, 3)}
        "before" -> %{"old.png" => png(2, 2), "gone.png" => png(5, 5)}
      end

    assert Map.keys(widget.images) |> Enum.sort() == Map.keys(expected) |> Enum.sort(), label

    for {name, bytes} <- expected do
      assert {:ok, ^bytes, _meta} = Widgets.image("rain", name), "#{label}: #{name}"
      assert widget.images[name]["sha256"] == Images.digest(bytes)
    end

    assert leftovers(folder) == [], "#{label}: #{inspect(leftovers(folder))}"
    widget
  end

  test "a crash after the picture is in place but before data.json keeps the copy data.json describes",
       %{folder: folder} do
    old = File.read!(Path.join(folder, "images/old.png"))

    # As a crash leaves it: the new picture in place, the old one kept
    # beside it, and data.json still describing the old one.
    File.ln!(
      Path.join(folder, "images/old.png"),
      Path.join(folder, "images/.old.png.abcdefgh.old")
    )

    File.rm!(Path.join(folder, "images/old.png"))
    File.write!(Path.join(folder, "images/old.png"), png(4, 4))

    assert {:ok, _} = Widgets.set_data("rain", %{"run" => "later"})

    assert File.read!(Path.join(folder, "images/old.png")) == old
    assert {:ok, ^old, _meta} = Widgets.image("rain", "old.png")
    assert leftovers(folder) == []
  end

  test "a kept copy that matches data.json is put back over a file that does not",
       %{folder: folder} do
    old = File.read!(Path.join(folder, "images/old.png"))
    File.write!(Path.join(folder, "images/.old.png.abcdefgh.tmp"), png(6, 6))
    File.write!(Path.join(folder, "images/.old.png.ijklmnop.old"), old)
    File.write!(Path.join(folder, "images/old.png"), png(4, 4))

    assert {:ok, _} = Widgets.set_data("rain", %{"run" => "later"})

    assert File.read!(Path.join(folder, "images/old.png")) == old
    assert leftovers(folder) == []
  end

  test "the copy in place is kept when it is the one data.json describes", %{folder: folder} do
    File.write!(Path.join(folder, "images/.old.png.abcdefgh.old"), png(4, 4))

    assert {:ok, _} = Widgets.set_data("rain", %{"run" => "later"})

    assert File.read!(Path.join(folder, "images/old.png")) == png(2, 2)
    assert leftovers(folder) == []
  end

  test "a kept copy is not deleted while data.json cannot be read", %{folder: folder} do
    File.write!(Path.join(folder, "images/.old.png.abcdefgh.old"), png(2, 2))
    File.write!(Path.join(folder, "images/old.png"), png(4, 4))
    File.write!(Path.join(folder, "data.json"), "not json")

    assert {:error, {:unreadable_data, "rain", _}} =
             Widgets.set_data("rain", %{"run" => "later"})

    assert File.read!(Path.join(folder, "images/.old.png.abcdefgh.old")) == png(2, 2)
  end

  test "a crash at every step of a write leaves the widget whole once swept",
       %{folder: folder, root: root} do
    steps = steps(folder, root)
    kinds = steps |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    assert kinds == [:finished, :kept, :placed, :removed, :staged]
    assert {:placed, Path.join(folder, "data.json")} in steps

    snapshot = Path.join(root, "pristine")
    File.cp_r!(folder, snapshot)

    for n <- 1..length(steps) do
      File.rm_rf!(folder)
      File.cp_r!(snapshot, folder)

      step = crash_at(n)
      label = "crash after #{inspect(step)} (step #{n} of #{length(steps)})"

      # The next write sweeps first; it changes only a value, so what it
      # finds is what the crash left, put right.
      assert {:ok, _} = Widgets.set_data("rain", %{}), label
      widget = assert_consistent(folder, label)

      # Once data.json is in place the write has happened.
      placed = Enum.find_index(steps, &(&1 == {:placed, Path.join(folder, "data.json")}))

      if n > placed,
        do: assert(widget.values["run"] == "after", label),
        else: assert(widget.values["run"] == "before", label)
    end
  end
end
