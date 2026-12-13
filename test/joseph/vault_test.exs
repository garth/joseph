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

      assert {:ok, path} = Vault.copy(:artefacts, "2026-12-08/task/report.txt", source)
      assert File.read!(path) == "findings"
      assert File.ls!(Path.dirname(path)) == ["report.txt"]
    end

    test "a copy that fails leaves nothing behind" do
      assert {:error, {:file, path, :enoent}} =
               Vault.copy(:artefacts, "task/report.txt", "/nonexistent/report.txt")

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
  end
end
