defmodule Joseph.Workspaces.Git.DirsTest do
  use ExUnit.Case, async: true

  alias Joseph.Workspaces.Git.Dirs

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-dirs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "project"))
    File.mkdir_p!(Path.join(dir, "outside/far"))
    on_exit(fn -> File.rm_rf!(dir) end)
    {dir, 0} = System.cmd("realpath", [dir])
    %{dir: String.trim(dir)}
  end

  test "a .. in a link's target is taken where the links before it have led", %{dir: dir} do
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
