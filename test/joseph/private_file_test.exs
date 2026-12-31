defmodule Joseph.PrivateFileTest do
  use ExUnit.Case, async: true

  alias Joseph.PrivateFile

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-private-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "writes a file only its owner may read, and leaves nothing beside it", %{dir: dir} do
    path = Path.join(dir, "secret.json")
    File.write!(path, "old")
    File.chmod!(path, 0o644)

    assert :ok = PrivateFile.write(path, ["new", " text"])
    assert File.read!(path) == "new text"
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert File.ls!(dir) == ["secret.json"]
  end

  test "replaces a link at the path instead of writing through it", %{dir: dir} do
    elsewhere = Path.join(dir, "elsewhere")
    File.write!(elsewhere, "keep")
    File.chmod!(elsewhere, 0o644)
    path = Path.join(dir, "launch.sh")
    File.ln_s!(elsewhere, path)

    assert :ok = PrivateFile.write(path, "token")
    assert File.read!(elsewhere) == "keep"
    assert Bitwise.band(File.stat!(elsewhere).mode, 0o777) == 0o644
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(path)
    assert File.read!(path) == "token"
  end

  test "makes the new file in another folder when it is told to", %{dir: dir} do
    # Where the file goes is somebody else's to write, so nothing is made
    # there under a name of its own that they could swap.
    theirs = Path.join(dir, "theirs")
    File.mkdir_p!(theirs)
    path = Path.join(theirs, "message")

    seen = fn ->
      assert File.ls!(theirs) == []
      assert Enum.any?(File.ls!(dir), &(&1 =~ ".joseph-"))
      :ok
    end

    assert :ok = PrivateFile.write(path, "text", temp_in: dir, before_rename: seen)
    assert File.read!(path) == "text"
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert File.ls!(dir) == ["theirs"]
    assert File.ls!(theirs) == ["message"]
  end

  test "makes it at the path it is given, one that ends in a slash too", %{dir: dir} do
    # There is no such file to replace, and what is made on the way there is
    # inside the folder the path names and not beside it.
    folder = Path.join(dir, "folder")
    File.mkdir_p!(folder)

    seen = fn ->
      assert File.ls!(dir) == ["folder"]
      assert [".joseph-" <> _] = File.ls!(folder)
      {:error, :seen}
    end

    assert {:error, :seen} = PrivateFile.write(folder <> "/", "text", before_rename: seen)
    assert File.ls!(folder) == []
  end

  test "says why it could not write", %{dir: dir} do
    assert {:error, :enoent} = PrivateFile.write(Path.join([dir, "missing", "x"]), "x")
  end

  test "makes the new file inside a folder only its owner may enter", %{dir: dir} do
    path = Path.join(dir, "secret.json")

    # As the service's umask would not: under 022 a new file starts 0644.
    {_, 0} = System.cmd("sh", ["-c", "umask 022; mkdir #{dir}/probe; touch #{dir}/probe/f"])
    assert Bitwise.band(File.stat!(Path.join(dir, "probe/f")).mode, 0o777) == 0o644
    File.rm_rf!(Path.join(dir, "probe"))

    seen =
      fn ->
        [folder] = Path.wildcard(path <> ".joseph-*")
        [new] = File.ls!(folder)
        send(self(), {:seen, File.stat!(folder).mode, File.stat!(Path.join(folder, new)).mode})
        :ok
      end

    assert :ok = PrivateFile.write(path, "token", before_rename: seen)
    assert_received {:seen, folder_mode, file_mode}
    assert Bitwise.band(folder_mode, 0o777) == 0o700
    assert Bitwise.band(file_mode, 0o777) == 0o600
    assert File.ls!(dir) == ["secret.json"]
  end

  test "replaces nothing when the check before the rename says no", %{dir: dir} do
    path = Path.join(dir, "config.json")
    File.write!(path, "theirs")

    assert {:error, :changed} =
             PrivateFile.write(path, "ours", before_rename: fn -> {:error, :changed} end)

    assert File.read!(path) == "theirs"
    assert File.ls!(dir) == ["config.json"]
  end
end
