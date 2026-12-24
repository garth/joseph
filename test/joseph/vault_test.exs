defmodule Joseph.VaultTest do
  use ExUnit.Case

  alias Joseph.Paths
  alias Joseph.Vault

  setup do
    on_exit(fn -> File.rm_rf!(Paths.get(:vault)) end)
    :ok
  end

  describe "dir/1" do
    test "is a folder of the vault, made when asked for" do
      dir = Vault.dir(:artefacts)

      assert dir == Path.join(Paths.get(:vault), "artefacts")
      assert File.dir?(dir)
    end

    test "can be put somewhere else" do
      elsewhere = Path.join(System.tmp_dir!(), "joseph-test/elsewhere")
      Application.put_env(:joseph, :vault_folders, artefacts: elsewhere)

      on_exit(fn ->
        Application.delete_env(:joseph, :vault_folders)
        File.rm_rf!(elsewhere)
      end)

      assert Vault.dir(:artefacts) == elsewhere
      assert Vault.dir(:digests) == Path.join(Paths.get(:vault), "digests")
    end

    test "ensure!/0 makes every folder" do
      Vault.ensure!()

      for folder <- Vault.folders() do
        assert File.dir?(Path.join(Paths.get(:vault), Atom.to_string(folder)))
      end
    end
  end

  describe "resolve/2" do
    test "gives the path of a file inside the folder" do
      assert {:ok, path} = Vault.resolve(:digests, "2026/12-08.md")
      assert path == Path.join(Paths.get(:vault), "digests/2026/12-08.md")
    end

    test "refuses a path that leaves the folder" do
      for path <- ["../secret", "a/../../b", "/etc/passwd", "", "a//b", "a/./b", "a/"] do
        assert Vault.resolve(:digests, path) == {:error, :invalid_path}
      end
    end

    test "refuses a path that passes through a link" do
      outside = Path.join(System.tmp_dir!(), "joseph-test/outside")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)

      File.ln_s!(outside, Path.join(Vault.dir(:digests), "link"))

      assert Vault.resolve(:digests, "link/file.md") == {:error, :invalid_path}
      assert Vault.resolve(:digests, "link") == {:error, :invalid_path}
    end
  end

  describe "write/3 and copy/3" do
    test "writes a file, making the folders above it" do
      assert {:ok, path} = Vault.write(:digests, "2026/12-08.md", "# Tuesday\n")
      assert File.read!(path) == "# Tuesday\n"
    end

    test "replaces a file and leaves no temporary file behind" do
      {:ok, _} = Vault.write(:digests, "today.md", "one")
      {:ok, path} = Vault.write(:digests, "today.md", "two")

      assert File.read!(path) == "two"
      assert File.ls!(Path.dirname(path)) == ["today.md"]
    end

    test "copies a file in" do
      source = Path.join(System.tmp_dir!(), "joseph-test/report-#{System.unique_integer()}.txt")
      File.mkdir_p!(Path.dirname(source))
      File.write!(source, "findings")
      on_exit(fn -> File.rm(source) end)

      assert {:ok, path} =
               Vault.copy(
                 :artefacts,
                 "2026-12-08/task/report.txt",
                 Path.dirname(source),
                 [Path.basename(source)]
               )

      assert File.read!(path) == "findings"
      assert File.ls!(Path.dirname(path)) == ["report.txt"]
    end

    test "a copy that fails leaves nothing behind" do
      assert {:error, {:file, path, :enoent}} =
               Vault.copy(:artefacts, "task/report.txt", "/nonexistent", ["report.txt"])

      assert File.ls!(Path.dirname(path)) == []
    end

    test "refuses a path outside the folder" do
      assert Vault.write(:digests, "../escape.md", "x") == {:error, :invalid_path}
      refute File.exists?(Path.join(Paths.get(:vault), "escape.md"))
    end

    test "writers to one folder take turns" do
      parent = self()

      first =
        Task.async(fn ->
          Vault.locked(:digests, fn ->
            send(parent, :first_in)
            Process.sleep(100)
            send(parent, :first_out)
          end)
        end)

      assert_receive :first_in

      second =
        Task.async(fn -> Vault.locked(:digests, fn -> send(parent, :second_in) end) end)

      Task.await(first)
      Task.await(second)

      assert {:messages, [:first_out, :second_in]} = Process.info(self(), :messages)
    end
  end

  describe "commit/2" do
    setup do
      dir = Vault.dir(:digests)
      File.write!(Path.join(dir, "a.md"), "old a")
      File.write!(Path.join(dir, "b.md"), "old b")
      %{dir: dir}
    end

    defp listing(dir), do: dir |> File.ls!() |> Enum.sort()

    test "writes, replaces and removes files together", %{dir: dir} do
      assert :ok =
               Vault.commit(:digests, [
                 {"a.md", "new a"},
                 {"sub/c.md", "new c"},
                 {"b.md", :delete},
                 {"missing.md", :delete}
               ])

      assert File.read!(Path.join(dir, "a.md")) == "new a"
      assert File.read!(Path.join(dir, "sub/c.md")) == "new c"
      refute File.exists?(Path.join(dir, "b.md"))
      assert listing(dir) == ["a.md", "sub"]
      assert File.stat!(Path.join(dir, "a.md")).links == 1
    end

    test "puts every file back when a later change fails", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "held.md/inside"))

      assert {:error, {:file, path, _reason}} =
               Vault.commit(:digests, [
                 {"a.md", "new a"},
                 {"c.md", "new c"},
                 {"b.md", :delete},
                 {"held.md", "cannot replace a folder"}
               ])

      assert path == Path.join(dir, "held.md")
      assert File.read!(Path.join(dir, "a.md")) == "old a"
      assert File.read!(Path.join(dir, "b.md")) == "old b"
      refute File.exists?(Path.join(dir, "c.md"))
      assert listing(dir) == ["a.md", "b.md", "held.md"]
      assert File.stat!(Path.join(dir, "a.md")).links == 1
    end

    test "refuses a path through a link before changing anything", %{dir: dir} do
      outside =
        Path.join(System.tmp_dir!(), "joseph-commit-#{System.unique_integer([:positive])}")

      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)
      File.ln_s!(outside, Path.join(dir, "out"))

      assert {:error, :invalid_path} =
               Vault.commit(:digests, [{"a.md", "new a"}, {"out/x.md", "escaped"}])

      assert File.read!(Path.join(dir, "a.md")) == "old a"
      assert File.ls!(outside) == []
    end

    test "names what it leaves beside a file" do
      assert Vault.leftover?(".data.json.AbCd_-12.tmp")
      assert Vault.leftover?(".radar.png.AbCd_-12.old")
      refute Vault.leftover?("radar.png")
      refute Vault.leftover?(".hidden")
    end

    test "a test can stop it at each step, as a crash would, with nothing undone", %{dir: dir} do
      Process.put({Vault, :step}, fn
        {:placed, path} = step -> if Path.basename(path) == "a.md", do: throw(step)
        _step -> :ok
      end)

      try do
        catch_throw(Vault.commit(:digests, [{"a.md", "new a"}, {"b.md", "new b"}]))
      after
        Process.delete({Vault, :step})
      end

      assert File.read!(Path.join(dir, "a.md")) == "new a"
      assert File.read!(Path.join(dir, "b.md")) == "old b"
      assert [".a.md." <> _, ".b.md." <> _, "a.md", "b.md"] = listing(dir)
    end
  end

  describe "sweep/3" do
    setup do
      dir = Path.join(Vault.dir(:digests), "day")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "a.md"), "in place")
      %{dir: dir}
    end

    defp files(dir), do: dir |> File.ls!() |> Enum.sort()

    test "by default keeps a file in place and removes what was left beside it", %{dir: dir} do
      File.write!(Path.join(dir, ".a.md.abcdefgh.old"), "kept")
      File.write!(Path.join(dir, ".a.md.ijklmnop.tmp"), "staged")

      assert :ok = Vault.sweep(:digests, ["day"])
      assert files(dir) == ["a.md"]
      assert File.read!(Path.join(dir, "a.md")) == "in place"
    end

    test "by default puts a kept copy back when its file is missing", %{dir: dir} do
      File.write!(Path.join(dir, ".b.md.abcdefgh.old"), "the only copy")
      File.write!(Path.join(dir, ".b.md.ijklmnop.tmp"), "staged")

      assert :ok = Vault.sweep(:digests, ["day"])
      assert files(dir) == ["a.md", "b.md"]
      assert File.read!(Path.join(dir, "b.md")) == "the only copy"
    end

    test "choose puts the copy it picks in place, and is given every candidate", %{dir: dir} do
      old = Path.join(dir, ".a.md.abcdefgh.old")
      tmp = Path.join(dir, ".a.md.ijklmnop.tmp")
      File.write!(old, "the right one")
      File.write!(tmp, "staged")
      me = self()

      choose = fn path, candidates ->
        send(me, {:candidates, path, candidates})
        {:keep, old}
      end

      assert :ok = Vault.sweep(:digests, ["day"], choose: choose)
      path = Path.join(dir, "a.md")
      assert_received {:candidates, ^path, [^path, ^old, ^tmp]}
      assert files(dir) == ["a.md"]
      assert File.read!(Path.join(dir, "a.md")) == "the right one"
    end

    test "choose can remove a file and every copy of it", %{dir: dir} do
      File.write!(Path.join(dir, ".a.md.abcdefgh.old"), "kept")
      File.write!(Path.join(dir, ".a.md.ijklmnop.tmp"), "staged")
      File.write!(Path.join(dir, ".b.md.abcdefgh.old"), "kept, its file gone")

      assert :ok = Vault.sweep(:digests, ["day"], choose: fn _path, _candidates -> :remove end)
      assert files(dir) == []
    end

    test "choose can leave everything as it is", %{dir: dir} do
      File.write!(Path.join(dir, ".a.md.abcdefgh.old"), "kept")

      assert :ok = Vault.sweep(:digests, ["day"], choose: fn _path, _candidates -> :leave end)
      assert files(dir) == [".a.md.abcdefgh.old", "a.md"]
    end

    @tag :capture_log
    test "a pick that is not a candidate changes nothing", %{dir: dir} do
      File.write!(Path.join(dir, ".a.md.abcdefgh.old"), "kept")
      outside = Path.join(dir, "elsewhere.md")
      File.write!(outside, "not a copy")

      assert :ok = Vault.sweep(:digests, ["day"], choose: fn _path, _c -> {:keep, outside} end)
      assert files(dir) == [".a.md.abcdefgh.old", "a.md", "elsewhere.md"]
      assert File.read!(Path.join(dir, "a.md")) == "in place"
    end
  end
end
