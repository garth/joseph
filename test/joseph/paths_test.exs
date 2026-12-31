defmodule Joseph.PathsTest do
  use ExUnit.Case, async: true

  alias Joseph.Paths

  setup do
    base = Path.join(System.tmp_dir!(), "joseph-paths-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    File.chmod!(base, 0o700)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  defp mode(path), do: Bitwise.band(File.lstat!(path).mode, 0o777)

  test "a private folder and its parent are made for the server's user alone", %{base: base} do
    dir = Path.join([base, "runtime", "opencode"])
    assert Paths.private_dir(dir) == {:ok, dir}
    assert mode(dir) == 0o700
    assert mode(Path.dirname(dir)) == 0o700
  end

  test "a parent another process left open is closed", %{base: base} do
    root = Path.join(base, "runtime")
    File.mkdir_p!(root)
    File.chmod!(root, 0o777)

    assert {:ok, _} = Paths.private_dir(Path.join(root, "opencode"))
    assert mode(root) == 0o700
  end

  test "a symbolic link in place of the folder or its parent is refused", %{base: base} do
    elsewhere = Path.join(base, "elsewhere")
    File.mkdir_p!(elsewhere)

    root = Path.join(base, "runtime")
    File.mkdir_p!(root)
    File.ln_s!(elsewhere, Path.join(root, "opencode"))
    assert {:error, message} = Paths.private_dir(Path.join(root, "opencode"))
    assert message =~ "symbolic link"

    File.ln_s!(elsewhere, Path.join(base, "linked"))
    assert {:error, message} = Paths.private_dir(Path.join([base, "linked", "opencode"]))
    assert message =~ "symbolic link"
    refute File.exists?(Path.join(elsewhere, "opencode"))
  end

  test "a folder above that others can write to is refused", %{base: base} do
    open = Path.join(base, "open")
    File.mkdir_p!(open)
    File.chmod!(open, 0o777)

    assert {:error, message} = Paths.private_dir(Path.join([open, "runtime", "opencode"]))
    assert message =~ "others can write to #{open}"
    refute File.exists?(Path.join(open, "runtime"))
  end

  test "a symbolic link above that is not root's is refused", %{base: base} do
    real = Path.join(base, "real")
    File.mkdir_p!(real)
    File.ln_s!(real, Path.join(base, "mine"))

    assert {:error, message} = Paths.private_dir(Path.join([base, "mine", "runtime", "x"]))
    assert message =~ "symbolic link that root does not own"
  end

  test "a file where a folder should be is refused", %{base: base} do
    root = Path.join(base, "runtime")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "opencode"), "")

    assert {:error, _} = Paths.private_dir(Path.join(root, "opencode"))
  end

  test "a runtime location that belongs to another user is refused" do
    # The root folder belongs to root, and the tests do not run as root.
    assert {:error, message} = Paths.private_dir("/joseph-paths-test")
    assert message == "/ belongs to another user"
    refute File.exists?("/joseph-paths-test")
  end

  describe "own_dir/1" do
    test "makes or closes the folder and leaves its parent as it is", %{base: base} do
      File.chmod!(base, 0o755)
      dir = Path.join(base, "own")

      assert Paths.own_dir(dir) == {:ok, dir}
      assert mode(dir) == 0o700
      File.chmod!(dir, 0o777)
      assert Paths.own_dir(dir) == {:ok, dir}
      assert mode(dir) == 0o700
      assert mode(base) == 0o755
    end

    test "refuses a link, and a parent others can write to", %{base: base} do
      File.mkdir!(Path.join(base, "real"))
      File.ln_s!("real", Path.join(base, "link"))
      assert {:error, _} = Paths.own_dir(Path.join(base, "link"))

      File.chmod!(base, 0o777)
      assert {:error, _} = Paths.own_dir(Path.join(base, "real"))
    end
  end
end
