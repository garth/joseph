defmodule Joseph.Editor.PreferencesTest do
  # The editor's configuration is the application's.
  use ExUnit.Case, async: false

  alias Joseph.Editor.Preferences

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "preferences")
    Joseph.EditorUpstream.configure("/nowhere.sock", preferences_dir: dir)
    %{dir: dir}
  end

  test "a file is saved for its owner alone and read back", %{dir: dir} do
    assert Preferences.all() == {:ok, %{}}
    assert {:ok, rev} = Preferences.put("settings.json", ~s({"a":1}), nil)
    assert {:ok, _} = Preferences.put("snippets/mine.code-snippets", "{}", nil)

    assert {:ok, %{"settings.json" => %{text: ~s({"a":1}), rev: ^rev}} = files} =
             Preferences.all()

    assert Map.keys(files) == ["settings.json", "snippets/mine.code-snippets"]
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(dir, "settings.json")).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.join(dir, "snippets")).mode, 0o777) == 0o700
  end

  test "a save has to name the version it replaces" do
    {:ok, first} = Preferences.put("settings.json", "1", nil)
    assert Preferences.put("settings.json", "2", nil) == {:error, :conflict}
    assert {:ok, _} = Preferences.put("settings.json", "2", first)
    assert Preferences.put("settings.json", "3", first) == {:error, :conflict}
    assert {:ok, %{"settings.json" => %{text: "2"}}} = Preferences.all()
  end

  test "a file is removed with no text" do
    {:ok, rev} = Preferences.put("snippets/a.json", "{}", nil)
    assert Preferences.put("snippets/a.json", nil, rev) == {:ok, nil}
    assert Preferences.all() == {:ok, %{}}
  end

  test "no other name is taken", %{dir: dir} do
    for name <- [
          "../settings.json",
          "/etc/passwd",
          "state.vscdb",
          "mcp.json",
          "kept/settings.json",
          "snippets/../settings.json",
          "snippets/.hidden.json",
          "snippets/a/b.json",
          "snippets/a.sh",
          "snippets/a\n.json",
          "snippets/" <> String.duplicate("a", 200) <> ".json",
          nil,
          1
        ] do
      assert Preferences.put(name, "{}", nil) == {:error, :invalid}, inspect(name)
      assert Preferences.keep(name, "{}") == {:error, :invalid}, inspect(name)
    end

    refute File.exists?(dir)
  end

  test "a text that is too long or not text is not taken" do
    long = String.duplicate("a", Preferences.max_bytes() + 1)
    assert Preferences.put("settings.json", long, nil) == {:error, :invalid}
    assert Preferences.put("settings.json", <<255>>, nil) == {:error, :invalid}
    assert Preferences.put("settings.json", 1, nil) == {:error, :invalid}
    assert Preferences.keep("settings.json", nil) == {:error, :invalid}
  end

  test "a link is not followed, and is not taken for a missing file", %{dir: dir, tmp_dir: tmp} do
    File.mkdir_p!(dir)
    secret = Path.join(tmp, "secret")
    File.write!(secret, "secret")
    File.ln_s!(secret, Path.join(dir, "settings.json"))
    assert Preferences.all() == {:error, :unreadable}
    assert Preferences.put("settings.json", "x", nil) == {:error, :unreadable}
    assert File.read!(secret) == "secret"
  end

  test "a browser's own copy is kept once, and the oldest go", %{dir: dir} do
    assert Preferences.keep("snippets/a.json", "mine") == :ok
    assert Preferences.keep("snippets/a.json", "mine") == :ok
    assert ["snippets-a.json." <> _ = file] = File.ls!(Path.join(dir, "kept"))
    assert File.read!(Path.join([dir, "kept", file])) == "mine"
    File.touch!(Path.join([dir, "kept", file]), 1)
    for n <- 1..100, do: assert(Preferences.keep("settings.json", "#{n}") == :ok)
    kept = File.ls!(Path.join(dir, "kept"))
    assert length(kept) == 100
    refute file in kept
    assert Preferences.all() == {:ok, %{}}
  end

  test "there is a limit to the snippet files" do
    for n <- 1..200, do: {:ok, _} = Preferences.put("snippets/#{n}.json", "{}", nil)
    assert Preferences.put("snippets/more.json", "{}", nil) == {:error, :too_many}
    assert {:ok, _} = Preferences.put("settings.json", "{}", nil)
  end

  test "nothing is kept without a folder" do
    Joseph.EditorUpstream.configure("/nowhere.sock")
    refute Preferences.enabled?()
    assert Preferences.put("settings.json", "{}", nil) == {:error, :disabled}
  end
end
