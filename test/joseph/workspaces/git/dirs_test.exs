defmodule Joseph.Workspaces.Git.DirsTest do
  # Where a path really leads: what the server judges has to be what the
  # kernel opens.
  use ExUnit.Case, async: true

  alias Joseph.Workspaces.Git.Dirs

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-test/dirs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: Dirs.real(dir)}
  end

  # The kernel's own answer: the name of the folder a process is in once
  # it has gone there.
  defp kernel(path) do
    {output, 0} = System.cmd("sh", ["-c", ~s(cd -P -- "$1" && pwd -P), "sh", path])
    String.trim(output)
  end

  test "a link followed by .. leads where the kernel goes", %{dir: dir} do
    for folder <- ~w(a/b/c x/y outside a/outside x/outside),
        do: File.mkdir_p!(Path.join(dir, folder))

    # `a/b/c/link` leads to `x/y`, so `a/b/c/link/../outside` is
    # `x/outside`, and not `a/b/c/outside`.
    File.ln_s!(Path.join(dir, "x/y"), Path.join(dir, "a/b/c/link"))
    File.ln_s!("b/c/link/../outside", Path.join(dir, "a/hop"))
    File.ln_s!("./b/../b/c/link/..", Path.join(dir, "a/dots"))
    File.ln_s!("../../../../../../../../../../../../../../../..", Path.join(dir, "a/top"))

    for {path, leads} <- [
          {"a/hop", "x/outside"},
          {"a/dots", "x"},
          {"a/dots/outside", "x/outside"},
          {"a/b/c/link/../outside", "x/outside"}
        ] do
      path = Path.join(dir, path)
      assert Dirs.real(path) == Path.join(dir, leads)
      assert Dirs.real(path) == kernel(path)
    end

    assert Dirs.real(Path.join(dir, "a/top")) == "/"
  end

  test "the names passed are those of the folders the kernel goes through", %{dir: dir} do
    for folder <- ~w(a/b x/y x/outside), do: File.mkdir_p!(Path.join(dir, folder))
    File.ln_s!(Path.join(dir, "x/y"), Path.join(dir, "a/b/link"))
    File.ln_s!("b/link/../outside", Path.join(dir, "a/hop"))

    passed = Dirs.passed(Path.join(dir, "a/hop"))

    for name <- ~w(a a/hop a/b a/b/link x x/y x/outside),
        do: assert(Path.join(dir, name) in passed, name)

    refute Path.join(dir, "a/b/outside") in passed
    refute Path.join(dir, "a/outside") in passed
  end

  test "what is not there is kept as it is, and a circle of links ends", %{dir: dir} do
    assert Dirs.real(Path.join(dir, "none/at/all")) == Path.join(dir, "none/at/all")
    File.ln_s!("two", Path.join(dir, "one"))
    File.ln_s!("one", Path.join(dir, "two"))
    assert String.starts_with?(Dirs.real(Path.join(dir, "one")), dir)
  end

  test "a .. in a link's target is taken where the links before it have led", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "project"))
    File.mkdir_p!(Path.join(dir, "outside/far"))

    link = &File.ln_s!(&1, Path.join([dir, "project", &2]))
    link.("../outside/far", "deep")
    link.("deep/../rules", "through")
    link.("./deep/.././far/rules", "dots")
    link.("#{dir}/project/deep/../rules", "absolute")
    link.("../../../../../../../../../../..", "root")
    link.("nothing/../deep/x", "missing")
    link.("loop", "loop")

    for {name, real} <- %{
          "through" => "outside/rules",
          "dots" => "outside/far/rules",
          "absolute" => "outside/rules",
          "through/below" => "outside/rules/below",
          "missing" => "outside/far/x",
          "deep" => "outside/far"
        } do
      path = Path.join([dir, "project", name])
      assert Dirs.real(path) == Path.join(dir, real), name
      assert System.cmd("realpath", ["-m", path]) == {Path.join(dir, real) <> "\n", 0}, name
    end

    assert Dirs.real(Path.join(dir, "project/root")) == "/"
    assert is_binary(Dirs.real(Path.join(dir, "project/loop")))
  end
end
