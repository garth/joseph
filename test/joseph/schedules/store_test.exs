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

    opts = [name: nil, dir: dir, topic: topic, poll_interval: context[:poll_interval]]
    {:ok, dir: dir, opts: opts}
  end

  defp start(opts), do: start_supervised!({Store, opts})

  defp put(dir, name, text), do: File.write!(Path.join(dir, name), text)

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
    store = start(opts)
    assert_received {:schedules_changed, %{added: ["nightly", "weekly"]}}

    put(dir, "nightly.md", "---\nevery: 6h\n---\n")

    {changes, log} = with_log(fn -> Store.reload(store) end)
    assert %{removed: ["nightly"], problems: %{"nightly.md" => [_]}} = changes
    assert_received {:schedules_changed, %{removed: ["nightly"]}}
    assert [%{id: "weekly"}] = Store.list(store)
    assert log =~ "nightly.md"

    # The same problem is not logged at every reading.
    # Only schedule lines count: a warning from another test running at the
    # same time can land in the capture, and is not this store's.
    again = capture_log(fn -> Store.reload(store) end)
    refute again =~ "nightly.md"
    refute again =~ "Schedule file"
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
end
