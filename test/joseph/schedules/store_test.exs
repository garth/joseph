defmodule Joseph.Schedules.StoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Joseph.Schedules.Store

  @good "---\nevery: 6h\n---\nDo the thing.\n"

  setup context do
    unique = "#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "joseph-test/schedules-#{unique}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    topic = "schedules-#{unique}"
    Phoenix.PubSub.subscribe(Joseph.PubSub, topic)

    # Each file is opened by a helper process, given a second by default.
    # With the whole suite running, a helper can take longer than that, and
    # the file then reads as one that cannot be opened: a schedule kept that
    # should have gone, or a problem logged again. These tests are not about
    # that, so they wait as long as it takes.
    opts = [
      name: nil,
      dir: dir,
      topic: topic,
      poll_interval: context[:poll_interval],
      open_timeout: 30_000
    ]

    {:ok, dir: dir, opts: opts}
  end

  defp start(opts), do: start_supervised!({Store, opts})

  # Written as the vault writes, to a temporary file and then renamed: a
  # store that polls could otherwise read the file between `File.write!/2`
  # emptying it and writing it, and see it removed and added again.
  defp put(dir, name, text) do
    temporary = Path.join(dir, ".#{name}.#{System.unique_integer([:positive])}.tmp")
    File.write!(temporary, text)
    File.rename!(temporary, Path.join(dir, name))
  end

  test "reads the folder when it starts", %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    put(dir, "weekly.md", "---\nwhen: \"0 7 * * MON\"\n---\nLook at the week.\n")

    store = start(opts)

    assert [%{id: "nightly"}, %{id: "weekly"}] = Store.list(store)
    assert %{trigger: {:cron, "0 7 * * MON"}} = Store.get(store, "weekly")
    assert Store.get(store, "monthly") == nil
    assert Store.problems(store) == %{}
  end

  test "has no schedules when the folder is not there", %{dir: dir, opts: opts} do
    File.rm_rf!(dir)
    store = start(opts)

    assert Store.list(store) == []
    assert Store.problems(store) == %{}
  end

  test "a schedule can be added, changed and removed while it runs", %{dir: dir, opts: opts} do
    store = start(opts)
    assert Store.list(store) == []

    put(dir, "nightly.md", @good)
    assert %{added: ["nightly"], changed: [], removed: []} = Store.reload(store)
    assert_received {:schedules_changed, %{added: ["nightly"]}}
    assert %{trigger: {:every, 21_600}} = Store.get(store, "nightly")

    put(dir, "nightly.md", "---\nevery: 12h\n---\nDo the thing.\n")
    assert %{added: [], changed: ["nightly"], removed: []} = Store.reload(store)
    assert_received {:schedules_changed, %{changed: ["nightly"]}}
    assert %{trigger: {:every, 43_200}} = Store.get(store, "nightly")

    File.rm!(Path.join(dir, "nightly.md"))
    assert %{added: [], changed: [], removed: ["nightly"]} = Store.reload(store)
    assert_received {:schedules_changed, %{removed: ["nightly"]}}
    assert Store.list(store) == []
  end

  @tag poll_interval: 20
  test "notices a change by itself, with nothing asking", %{dir: dir, opts: opts} do
    store = start(opts)

    put(dir, "nightly.md", @good)
    assert_receive {:schedules_changed, %{added: ["nightly"]}}, 10_000

    put(dir, "nightly.md", "---\nevery: 12h\n---\nDo the thing.\n")
    assert_receive {:schedules_changed, %{changed: ["nightly"]}}, 10_000

    File.rm!(Path.join(dir, "nightly.md"))
    assert_receive {:schedules_changed, %{removed: ["nightly"]}}, 10_000
    assert Store.list(store) == []
  end

  test "says nothing when nothing changed", %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    store = start(opts)
    assert_received {:schedules_changed, %{added: ["nightly"]}}

    assert %{added: [], changed: [], removed: []} = Store.reload(store)
    refute_received {:schedules_changed, _}
  end

  test "a bad file is reported and the others stay in use", %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    put(dir, "broken.md", "---\nevery: whenever\noverlap: maybe\n---\nDo it.\n")
    put(dir, "unreadable.md", "---\nevery: [6h\n---\nDo it.\n")
    put(dir, "Not An ID.md", @good)
    put(dir, "binary.md", <<0xFF, 0xFE, 0x00>>)

    {store, log} = with_log(fn -> start(opts) end)

    assert [%{id: "nightly"}] = Store.list(store)

    problems = Store.problems(store)
    assert Map.keys(problems) == ["Not An ID.md", "binary.md", "broken.md", "unreadable.md"]
    assert [every, overlap] = problems["broken.md"]
    assert every =~ "every must be a time"
    assert overlap =~ "overlap must be one of"
    assert [yaml] = problems["unreadable.md"]
    assert yaml =~ "front matter: "
    assert problems["binary.md"] == ["the file is not UTF-8 text"]

    assert log =~ "Schedule file broken.md is not in use: every must be a time"
  end

  test "a schedule whose file goes bad is out of use until it is mended",
       %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    put(dir, "weekly.md", @good)

    # A capture holds what every process logs while it runs, and other
    # tests' stores log "Schedule file ..." lines too, so this store's
    # lines carry a label of its own and only those are looked at.
    label = "Schedule #{System.unique_integer([:positive])}"
    store = start(Keyword.put(opts, :label, label))
    assert_received {:schedules_changed, %{added: ["nightly", "weekly"]}}

    put(dir, "nightly.md", "---\nevery: 6h\n---\n")

    {changes, log} = with_log(fn -> Store.reload(store) end)
    assert %{removed: ["nightly"], problems: %{"nightly.md" => [_]}} = changes
    assert_received {:schedules_changed, %{removed: ["nightly"]}}
    assert [%{id: "weekly"}] = Store.list(store)
    assert log =~ "#{label} file nightly.md is not in use"

    # The same problem is not logged at every reading.
    again = capture_log(fn -> Store.reload(store) end)
    refute again =~ "#{label} file"
    refute_received {:schedules_changed, _}

    put(dir, "nightly.md", @good)
    assert %{added: ["nightly"], problems: problems} = Store.reload(store)
    assert problems == %{}
    assert [%{id: "nightly"}, %{id: "weekly"}] = Store.list(store)
  end

  test "leaves alone what is not a schedule file", %{dir: dir, opts: opts} do
    put(dir, ".nightly.md.abc123.tmp", "half a fi")
    put(dir, ".hidden.md", @good)
    put(dir, "notes.txt", "not a schedule")
    File.mkdir_p!(Path.join(dir, "folder.md"))

    store = start(opts)

    assert Store.list(store) == []
    assert Store.problems(store) == %{}
  end

  test "does not follow a link", %{dir: dir, opts: opts} do
    target = Path.join(dir, "target.txt")
    File.write!(target, @good)
    File.ln_s!(target, Path.join(dir, "linked.md"))

    {store, _log} = with_log(fn -> start(opts) end)

    assert Store.list(store) == []
    assert %{"linked.md" => [problem]} = Store.problems(store)
    assert problem =~ "link"
  end

  # A parser that raises on everything, standing for one that meets YAML
  # it did not expect.
  defmodule Raising do
    def parse(_id, _text), do: raise(ArgumentError, "cannot convert the given list to a string")
  end

  test "a parser that raises makes a problem of that file alone", %{dir: dir, opts: opts} do
    put(dir, "odd.md", @good)
    {store, _log} = with_log(fn -> start(Keyword.put(opts, :parser, Raising)) end)

    assert Store.list(store) == []
    assert %{"odd.md" => [problem]} = Store.problems(store)
    assert problem =~ "ArgumentError"
    refute problem =~ "convert"
  end

  test "a key that is not a word is a problem, not a crash", %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    put(dir, "odd.md", "---\nevery: 6h\n? [a, {b: c}]\n: 1\n---\nDo it.\n")
    {store, _log} = with_log(fn -> start(opts) end)

    assert [%{id: "nightly"}] = Store.list(store)
    assert %{"odd.md" => [problem]} = Store.problems(store)
    assert problem =~ "every key must be a word"
  end

  defp unreadable?(path), do: match?({:error, :eacces}, File.read(path))

  test "a file that cannot be read keeps the version read before", %{dir: dir, opts: opts} do
    path = Path.join(dir, "nightly.md")
    put(dir, "nightly.md", @good)
    store = start(opts)
    version = hd(Store.list(store)).version

    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o600) end)

    if unreadable?(path) do
      {_changes, log} = with_log(fn -> Store.reload(store) end)
      assert [%{id: "nightly", version: ^version}] = Store.list(store)
      assert %{"nightly.md" => [problem]} = Store.problems(store)
      assert problem =~ "cannot"
      assert log =~ "nightly.md"

      # One that was never read has no version to keep.
      put(dir, "weekly.md", @good)
      File.chmod!(Path.join(dir, "weekly.md"), 0o000)
      with_log(fn -> Store.reload(store) end)
      assert [%{id: "nightly"}] = Store.list(store)

      File.chmod!(path, 0o600)
      Store.reload(store)
      assert [%{id: "nightly"}] = Store.list(store)
      assert Map.keys(Store.problems(store)) == ["weekly.md"]
    end
  end

  test "a folder that cannot be read keeps every schedule", %{dir: dir, opts: opts} do
    put(dir, "nightly.md", @good)
    put(dir, "weekly.md", @good)
    store = start(opts)

    File.chmod!(dir, 0o000)
    on_exit(fn -> File.chmod(dir, 0o700) end)

    if match?({:error, :eacces}, File.ls(dir)) do
      {changes, _log} = with_log(fn -> Store.reload(store) end)
      assert changes.removed == []
      assert [%{id: "nightly"}, %{id: "weekly"}] = Store.list(store)
      assert [_] = Map.values(Store.problems(store))
    end

    File.chmod!(dir, 0o700)
  end

  test "does not read a hard link or wait on a FIFO", %{dir: dir, opts: opts} do
    target = Path.join(dir, "target.txt")
    File.write!(target, @good)
    File.ln!(target, Path.join(dir, "linked.md"))
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "fifo.md")])
    put(dir, "nightly.md", @good)

    {store, _log} = with_log(fn -> start(opts) end)

    assert [%{id: "nightly"}] = Store.list(store)
    assert %{"linked.md" => [problem]} = Store.problems(store)
    assert problem =~ "hard link"
  end
end
