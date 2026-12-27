defmodule Joseph.Editor.PreferencesTest do
  # The editor's configuration is the application's.
  use ExUnit.Case, async: false

  alias Joseph.Editor.Preferences

  @s "settings.json"
  @a "snippets/a.json"

  setup do
    base = Path.join(System.tmp_dir!(), "joseph-prefs-#{System.unique_integer([:positive])}")
    File.mkdir!(base)
    File.chmod!(base, 0o700)
    on_exit(fn -> File.rm_rf(base) end)
    dir = Path.join(base, "preferences")
    Joseph.EditorUpstream.configure("/nowhere.sock", preferences_dir: dir)
    %{base: base, dir: dir}
  end

  defp rev(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  # A browser is what it has and what it last agreed on. It sends both and
  # does as it is told, as assets/js/editor_preferences.js does.
  defp browser(files \\ %{}), do: %{files: files, base: %{}, known: %{}}

  defp sync(browser) do
    names = Enum.uniq(Map.keys(browser.files) ++ Map.keys(browser.base))

    sent =
      Map.new(names, &{&1, %{"text" => browser.files[&1], "base" => browser.base[&1]}})

    {:ok, answer} = Preferences.exchange(sent, browser.known)

    files =
      Enum.reduce(answer.files, browser.files, fn
        {name, %{text: nil}}, files -> Map.delete(files, name)
        {name, %{text: text}}, files -> Map.put(files, name, text)
        {_name, _agreed}, files -> files
      end)

    base = for {name, %{rev: rev}} when rev != nil <- answer.files, into: %{}, do: {name, rev}
    refused = Map.take(browser.base, Map.keys(answer.refused))

    %{
      files: files,
      base: Map.merge(base, refused),
      known: %{"store" => answer.store, "saves" => answer.saves}
    }
  end

  defp edit(browser, name, text), do: put_in(browser.files[name], text)
  defp delete(browser, name), do: update_in(browser.files, &Map.delete(&1, name))
  defp here, do: Preferences.all() |> elem(1)

  defp kept(dir) do
    case File.ls(Path.join(dir, "kept")) do
      {:ok, names} -> names |> Enum.map(&File.read!(Path.join([dir, "kept", &1]))) |> Enum.sort()
      _ -> []
    end
  end

  describe "who wins" do
    test "the first browser's files go up, and the next one gets them", %{dir: dir} do
      one = sync(browser(%{@s => "1", @a => "{}"}))
      assert sync(browser()).files == one.files
      assert here() == one.files
      assert kept(dir) == []
    end

    test "an edit and a deletion reach the other browser", %{dir: dir} do
      one = sync(browser(%{@s => "1", @a => "{}"}))
      two = browser() |> sync() |> edit(@s, "2") |> delete(@a) |> sync()
      assert two.files == %{@s => "2"}
      assert sync(one).files == %{@s => "2"}
      assert here() == %{@s => "2"}
      # A deletion can be a mistake.
      assert kept(dir) == ["{}"]
    end

    test "a browser that has its own takes the server's, and its file is kept whole", %{dir: dir} do
      sync(browser(%{@s => ~s({"a":1})}))
      two = sync(browser(%{@s => "// mine\n{\"b\":2}"}))
      assert two.files == %{@s => ~s({"a":1})}
      assert kept(dir) == ["// mine\n{\"b\":2}"]
    end

    test "a file of comments alone is kept like any other", %{dir: dir} do
      sync(browser(%{@s => ~s({"a":1})}))
      sync(browser(%{@s => "// only a note"}))
      assert kept(dir) == ["// only a note"]
    end

    test "an edit of an older version loses, and is kept", %{dir: dir} do
      one = sync(browser(%{@s => "1"}))
      browser() |> sync() |> edit(@s, "theirs") |> sync()
      one = one |> edit(@s, "mine") |> sync()
      assert one.files == %{@s => "theirs"}
      assert here() == %{@s => "theirs"}
      assert kept(dir) == ["mine"]
      # And the browser goes on from there.
      one |> edit(@s, "again") |> sync()
      assert here() == %{@s => "again"}
    end

    test "what was deleted elsewhere stays deleted, even where it was edited", %{dir: dir} do
      one = sync(browser(%{@a => "1"}))
      two = sync(browser())
      two |> delete(@a) |> sync()
      one = one |> edit(@a, "2") |> sync()
      assert one.files == %{}
      assert here() == %{}
      assert kept(dir) == ["1", "2"]
      # Making it again is a new file.
      one |> edit(@a, "3") |> sync()
      assert here() == %{@a => "3"}
    end

    test "a deletion of an older version brings the newer one back" do
      one = sync(browser(%{@a => "1"}))
      browser() |> sync() |> edit(@a, "2") |> sync()
      assert (one |> delete(@a) |> sync()).files == %{@a => "2"}
      assert here() == %{@a => "2"}
    end

    test "an edit made after an answer that was lost is not taken for an old one", %{dir: dir} do
      first = sync(browser(%{@s => "0", @a => "x"}))
      # The server takes both, and the browser never hears.
      first |> edit(@s, "1") |> delete(@a) |> sync()

      sent = %{
        @s => %{"text" => "2", "base" => rev("0"), "sent" => [rev("1")]},
        @a => %{"text" => "y", "base" => rev("x"), "sent" => ["gone"]}
      }

      assert {:ok, %{files: files}} = Preferences.exchange(sent, first.known)
      assert files == %{@s => %{rev: rev("2")}, @a => %{rev: rev("y")}}
      assert here() == %{@s => "2", @a => "y"}
      assert kept(dir) == ["x"]
    end
  end

  describe "a store that is lost" do
    test "is filled again by a browser that has changed nothing", %{dir: dir} do
      one = sync(browser(%{@s => "1", @a => "{}"}))

      for lose <- [&File.rm_rf!/1, fn dir -> File.rm_rf!(dir) && File.mkdir!(dir) end] do
        lose.(dir)
        assert sync(one).files == one.files
        assert here() == one.files
      end
    end

    test "or put back from an older copy, costs a browser nothing it had", %{dir: dir, base: base} do
      one = sync(browser(%{@s => "1"}))
      File.cp_r!(dir, Path.join(base, "copy"))
      one = one |> edit(@s, "2") |> edit(@a, "new") |> sync()
      File.rm_rf!(dir)
      File.rename!(Path.join(base, "copy"), dir)

      one = sync(one)
      assert one.files == %{@s => "1", @a => "new"}
      assert here() == one.files
      assert kept(dir) == ["2"]
    end

    test "or only partly there, keeps what a browser then removes", %{dir: dir} do
      one = sync(browser(%{@s => "1", @a => "{}"}))
      File.rm_rf!(Path.join(dir, "snippets"))
      assert sync(one).files == %{@s => "1"}
      assert kept(dir) == ["{}"]
    end

    test "a damaged store.json is a new store", %{dir: dir} do
      one = sync(browser(%{@a => "{}"}))
      File.write!(Path.join(dir, "store.json"), "{")
      File.rm!(Path.join(dir, @a))
      assert sync(one).files == %{@a => "{}"}
    end
  end

  test "an emptied browser deletes nothing" do
    one = sync(browser(%{@s => "1", @a => "{}"}))
    assert sync(browser()).files == one.files
    assert here() == one.files
  end

  describe "kept files" do
    test "are kept once each, and none is removed for a newer one", %{dir: dir} do
      mine = Map.new(1..150, &{"snippets/#{&1}.json", "mine #{&1}"})
      sync(browser(Map.new(mine, fn {name, _} -> {name, "theirs"} end)))
      for _ <- 1..2, do: sync(browser(mine))
      assert kept(dir) == mine |> Map.values() |> Enum.sort()
    end

    test "that have no room are refused, and both sides stay as they are", %{dir: dir} do
      sync(browser(%{@s => "theirs"}))
      kept = Path.join(dir, "kept")
      File.mkdir!(kept)
      for n <- 1..1_000, do: File.write!(Path.join(kept, "#{n}"), "")
      sent = %{@s => %{"text" => "mine"}, @a => %{"text" => "{}"}}

      assert {:ok, %{refused: %{@s => :kept_full}, files: files}} =
               Preferences.exchange(sent, %{})

      # The others go on.
      assert files == %{@a => %{rev: rev("{}")}}
      assert here() == %{@s => "theirs", @a => "{}"}

      File.rm!(Path.join(kept, "1"))
      assert {:ok, %{refused: none}} = Preferences.exchange(sent, %{})
      assert none == %{}
      assert "mine" in kept(dir)
    end

    test "are limited in their size together", %{dir: dir} do
      sync(browser(%{@s => "theirs"}))
      kept = Path.join(dir, "kept")
      File.mkdir!(kept)
      {:ok, io} = File.open(Path.join(kept, "large"), [:write])
      {:ok, _} = :file.position(io, 50_000_000)
      :ok = :file.truncate(io)
      File.close(io)

      assert {:ok, %{refused: %{@s => :kept_full}}} =
               Preferences.exchange(%{@s => %{"text" => "mine"}}, %{})
    end
  end

  describe "the folder" do
    test "and its files are for their owner alone", %{dir: dir} do
      sync(browser(%{@s => "1", @a => "{}"}))
      sync(browser(%{@s => "2"}))
      mode = &Bitwise.band(File.stat!(Path.join(dir, &1)).mode, 0o777)
      assert Enum.map(["", "snippets", "kept"], mode) == [0o700, 0o700, 0o700]
      assert Enum.map([@s, @a, "store.json"], mode) == [0o600, 0o600, 0o600]
    end

    test "is closed when it was open to others", %{dir: dir} do
      File.mkdir!(dir)
      File.chmod!(dir, 0o777)
      assert here() == %{}
      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    end

    test "is not taken through a link, nor are those inside it", %{dir: dir, base: base} do
      project = Path.join(base, "project")
      File.mkdir_p!(Path.join(project, "snippets"))
      File.write!(Path.join(project, "tasks.json"), "planted")
      File.write!(Path.join(project, @a), "planted")
      File.ln_s!(project, dir)
      assert {:error, {:folder, why}} = Preferences.all()
      assert why =~ "symbolic link"
      assert {:error, {:folder, _}} = Preferences.exchange(%{@s => %{"text" => "1"}}, %{})
      refute File.exists?(Path.join(project, @s))

      File.rm!(dir)
      File.mkdir!(dir)
      File.ln_s!(Path.join(project, "snippets"), Path.join(dir, "snippets"))
      assert {:error, {:folder, _}} = Preferences.all()

      File.rm!(Path.join(dir, "snippets"))
      sync(browser(%{@s => "1"}))
      File.ln_s!(project, Path.join(dir, "kept"))
      assert {:error, {:folder, _}} = Preferences.exchange(%{@s => %{"text" => "2"}}, %{})
      assert here() == %{@s => "1"}
    end

    test "is not taken below one that others can write to", %{base: base} do
      open = Path.join(base, "open")
      File.mkdir!(open)
      File.chmod!(open, 0o777)
      Joseph.EditorUpstream.configure("/nowhere.sock", preferences_dir: Path.join(open, "p"))
      assert {:error, {:folder, why}} = Preferences.all()
      assert why =~ "others can write"
    end

    test "a linked file is not followed, and is not taken for a missing one", context do
      File.mkdir!(context.dir)
      secret = Path.join(context.base, "secret")
      File.write!(secret, "secret")
      File.ln_s!(secret, Path.join(context.dir, @s))
      assert Preferences.all() == {:error, :unreadable}
      assert Preferences.exchange(%{@s => %{"text" => "x"}}, %{}) == {:error, :unreadable}
      assert File.read!(secret) == "secret"
    end

    test "with more in it than is ever saved is not read", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "snippets"))
      for n <- 1..201, do: File.write!(Path.join(dir, "snippets/#{n}.json"), "{}")
      assert Preferences.all() == {:error, {:store, :too_many}}

      File.rm_rf!(Path.join(dir, "snippets"))
      File.mkdir!(Path.join(dir, "snippets"))
      long = String.duplicate("a", 900_000)
      for n <- 1..5, do: File.write!(Path.join(dir, "snippets/#{n}.json"), long)
      assert Preferences.all() == {:error, {:store, :too_much}}
    end
  end

  describe "limits" do
    test "on names", %{dir: dir} do
      bad = [
        "../settings.json",
        "/etc/passwd",
        "state.vscdb",
        "store.json",
        "mcp.json",
        "kept/settings.json",
        "snippets/../settings.json",
        "snippets/.hidden.json",
        "snippets/a/b.json",
        "snippets/a.sh",
        "snippets/a\n.json",
        "snippets/" <> String.duplicate("日", 66) <> ".json",
        "snippets/" <> <<255>> <> ".json"
      ]

      sent = Map.new(bad, &{&1, %{"text" => "{}"}})
      assert {:ok, %{refused: refused, files: files}} = Preferences.exchange(sent, %{})
      assert files == %{}
      assert refused == Map.new(bad, &{&1, :invalid})
      assert File.ls!(dir) == ["store.json"]
    end

    test "leave room for the longest name to be written and kept", %{dir: dir} do
      name = "snippets/" <> String.duplicate("日", 65) <> ".json"
      assert byte_size(name) == 9 + 200
      sync(browser(%{name => "1"}))
      sync(browser(%{name => "2"}))
      assert here() == %{name => "1"}
      assert kept(dir) == ["2"]
    end

    test "on what a file holds" do
      long = String.duplicate("a", Preferences.max_bytes() + 1)

      for text <- [long, <<255>>, 1, %{}] do
        assert {:ok, %{refused: %{@s => :invalid}}} =
                 Preferences.exchange(%{@s => %{"text" => text}}, %{})
      end

      assert Preferences.exchange(%{@s => "text"}, %{}) == {:error, :invalid}
      assert Preferences.exchange([], %{}) == {:error, :invalid}
    end

    test "on the number of snippet files, which a renamed one keeps to", %{dir: dir} do
      full = sync(browser(Map.new(1..200, &{"snippets/#{&1}.json", "#{&1}"})))

      assert {:ok, %{refused: %{"snippets/more.json" => :too_many}}} =
               Preferences.exchange(%{"snippets/more.json" => %{"text" => ""}}, %{})

      full |> delete("snippets/7.json") |> edit("snippets/1a.json", "7") |> sync()
      assert here()["snippets/1a.json"] == "7"
      assert length(File.ls!(Path.join(dir, "snippets"))) == 200
    end

    test "on the size of them all" do
      long = String.duplicate("a", 900_000)
      sent = Map.new(1..5, &{"snippets/#{&1}.json", %{"text" => long}})
      assert {:ok, %{refused: refused}} = Preferences.exchange(sent, %{})
      assert refused == %{"snippets/5.json" => :too_much}
    end
  end

  test "nothing is read or changed once it is no longer allowed", %{dir: dir} do
    one = sync(browser(%{@s => "1", @a => "{}"}))
    stop = fn -> {:stopped, :logged_out} end
    assert Preferences.exchange(%{}, %{}, stop) == {:stopped, :logged_out}

    sent = %{
      @s => %{"text" => "2", "base" => one.base[@s]},
      @a => %{"text" => nil, "base" => one.base[@a]}
    }

    # Whichever change it is asked before, that one is not made.
    results =
      for allowed_times <- 0..5 do
        asked = :counters.new(1, [])

        Preferences.exchange(sent, one.known, fn ->
          :counters.add(asked, 1, 1)
          if :counters.get(asked, 1) > allowed_times, do: {:stopped, :held}, else: :ok
        end)

        {here()[@a], here()[@s]}
      end

    # The first look, the copy in `kept`, the count and the removal.
    assert Enum.take(results, 4) == List.duplicate({"{}", "1"}, 4)
    assert {nil, "1"} in results
    refute {"{}", "2"} in results
    assert List.last(results) == {nil, "2"}
    refute Enum.any?(File.ls!(dir), &(&1 =~ ".joseph-"))
  end

  test "a store that is held up is an error, and works again after", %{dir: dir} do
    test = self()

    holder =
      spawn_link(fn ->
        :global.trans({{Preferences, dir}, self()}, fn ->
          send(test, :held)
          receive do: (:go -> :ok)
        end)
      end)

    assert_receive :held
    assert Preferences.all() == {:error, :busy}
    send(holder, :go)
    assert here() == %{}
  end

  test "nothing is kept without a folder" do
    Joseph.EditorUpstream.configure("/nowhere.sock")
    refute Preferences.enabled?()
    assert Preferences.exchange(%{}, %{}) == {:error, :disabled}
  end
end
