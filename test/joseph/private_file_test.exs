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

  test "says why it could not write", %{dir: dir} do
    assert {:error, :enoent} = PrivateFile.write(Path.join([dir, "missing", "x"]), "x")
  end
end
