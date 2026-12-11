defmodule Joseph.MemoryTest do
  use Joseph.DataCase

  alias Joseph.Memory

  @memory """
  ---
  name: british-english
  description: Write in British English
  type: feedback
  source: user
  ---

  Write everything in British English.

  **Why:** the user asked for it.
  **How to apply:** every message and brief.
  """

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-memory-#{System.unique_integer([:positive])}")
    claude = Path.join(root, "claude")

    Application.put_env(:joseph, :vault_folders,
      coordinator: Path.join(root, "coordinator"),
      repos: Path.join(root, "repos")
    )

    Application.put_env(:joseph, :claude_config_dir, claude)
    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :claude_config_dir)

      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    %{root: root, claude: claude}
  end

  describe "the switch" do
    test "memory is on until it is turned off" do
      assert Memory.enabled?()
      assert :ok = Memory.put_enabled(false)
      refute Memory.enabled?()
      assert :ok = Memory.put_enabled(false)
      assert :ok = Memory.put_enabled(true)
      assert Memory.enabled?()
    end
  end

  describe "writing" do
    test "a memory is written with the server's dates, and listed" do
      assert {:ok, written} = Memory.write(:joseph, "british-english.md", @memory)
      assert written =~ ~r/^modified: \d{4}-\d\d-\d\dT/m
      assert written =~ ~r/^created: /m
      assert File.read!(Path.join(Memory.dir(:joseph), "british-english.md")) == written

      assert [entry] = Memory.list(:joseph)
      assert entry.name == "british-english"
      assert entry.type == "feedback"
      assert entry.source == "user"
      assert entry.problem == nil
      refute entry.indexed

      {:ok, _} =
        Memory.write(:joseph, "MEMORY.md", "- [British English](british-english.md) — spelling\n")

      assert [%{indexed: true}] = Memory.list(:joseph)
      assert Memory.files(:joseph) == ["british-english.md"]
    end

    test "a later write keeps created and moves modified" do
      {:ok, first} = Memory.write(:joseph, "a.md", @memory)
      [_, created] = Regex.run(~r/^created: (.*)$/m, first)

      {:ok, second} = Memory.write(:joseph, "a.md", String.replace(first, "British", "UK"))
      assert second =~ "created: #{created}"
      assert length(Regex.scan(~r/^modified:/m, second)) == 1
    end

    test "a memory needs its front matter" do
      assert {:error, {:invalid_memory, "a.md", problem}} =
               Memory.write(:joseph, "a.md", "Just a fact.")

      assert problem =~ "no front matter"

      bad_type = String.replace(@memory, "type: feedback", "type: wish")
      assert {:error, {:invalid_memory, _, problem}} = Memory.write(:joseph, "a.md", bad_type)
      assert problem =~ "type"

      no_source = String.replace(@memory, "source: user\n", "")
      assert {:error, {:invalid_memory, _, problem}} = Memory.write(:joseph, "a.md", no_source)
      assert problem =~ "source"

      assert Memory.files(:joseph) == []
    end

    test "the index takes any text" do
      assert {:ok, "anything"} = Memory.write(:joseph, "MEMORY.md", "anything")
    end

    test "secrets are refused" do
      secret =
        String.replace(@memory, "Write everything", "GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz1234")

      assert {:error, :secret} = Memory.write(:joseph, "a.md", secret)
      assert {:error, :secret} = Memory.write(:joseph, "MEMORY.md", "password: hunter2")
    end

    test "files over the limit are refused" do
      big = @memory <> String.duplicate("x", Memory.max_file_bytes())
      assert {:error, {:too_large, "a.md", _}} = Memory.write(:joseph, "a.md", big)
    end

    test "file names cannot leave the folder" do
      for name <- ["../x.md", "a/b.md", ".hidden.md", "x.txt", "", "/etc/passwd", "%2e%2e.md"] do
        assert {:error, {:invalid_name, ^name}} = Memory.write(:joseph, name, @memory)
        assert {:error, {:invalid_name, ^name}} = Memory.read(:joseph, name)
      end
    end

    test "a link in the folder is not followed", %{root: root} do
      File.mkdir_p!(Memory.dir(:joseph))
      outside = Path.join(root, "outside.md")
      File.write!(outside, "secret stuff")
      File.ln_s!(outside, Path.join(Memory.dir(:joseph), "link.md"))

      assert {:error, :invalid_path} = Memory.read(:joseph, "link.md")
      assert {:error, :invalid_path} = Memory.write(:joseph, "link.md", @memory)
      assert File.read!(outside) == "secret stuff"
      assert Memory.files(:joseph) == []
    end

    test "a repository's memory is only made for a configured repository" do
      assert {:ok, _} = Memory.write({:repo, "app"}, "tests.md", @memory)
      assert Memory.files({:repo, "app"}) == ["tests.md"]
      assert {:error, {:unknown_repo, "other"}} = Memory.write({:repo, "other"}, "a.md", @memory)
      assert {:error, {:unknown_repo, ".."}} = Memory.write({:repo, ".."}, "a.md", @memory)
      assert {:repo, "app"} in Memory.scopes()
    end
  end

  describe "deleting and renaming" do
    test "delete can take the file's line out of the index" do
      {:ok, _} = Memory.write(:joseph, "a.md", @memory)
      {:ok, _} = Memory.write(:joseph, "b.md", @memory)
      {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- [A](a.md) — a\n- [B](b.md) — b\n")

      assert :ok = Memory.delete(:joseph, "a.md", unindex: true)
      assert Memory.index(:joseph) == "- [B](b.md) — b\n"
      assert {:error, {:no_such_file, "a.md"}} = Memory.delete(:joseph, "a.md")
    end

    test "rename moves a memory, to another scope as well" do
      {:ok, _} = Memory.write(:joseph, "a.md", @memory)
      {:ok, _} = Memory.write(:joseph, "b.md", @memory)

      assert {:error, {:exists, "b.md"}} = Memory.rename(:joseph, "a.md", :joseph, "b.md")
      assert :ok = Memory.rename(:joseph, "a.md", {:repo, "app"}, "a.md")
      assert Memory.files(:joseph) == ["b.md"]
      assert Memory.files({:repo, "app"}) == ["a.md"]
    end
  end

  describe "the index in the instructions" do
    test "it is cut at 200 lines with a note" do
      lines = for n <- 1..250, do: "- [M#{n}](m#{n}.md) — memory #{n}"
      {:ok, _} = Memory.write(:joseph, "MEMORY.md", Enum.join(lines, "\n"))

      prompt = Memory.index_for_prompt(:joseph)
      assert prompt =~ "m200.md"
      refute prompt =~ "m201.md"
      assert prompt =~ "was cut here"
    end

    test "a short one is given whole, and none is empty" do
      assert Memory.index_for_prompt(:joseph) == ""
      {:ok, _} = Memory.write(:joseph, "MEMORY.md", "- [A](a.md) — a\n")
      assert Memory.index_for_prompt(:joseph) == "- [A](a.md) — a"
    end
  end

  describe "import" do
    setup %{claude: claude} do
      folder = Path.join([claude, "projects", "-home-user", "memory"])
      File.mkdir_p!(folder)

      File.write!(Path.join(folder, "user-profile.md"), """
      ---
      name: user-profile
      description: The user runs a small company
      metadata:
        type: user
      ---

      The user runs a small company.
      """)

      File.write!(Path.join(folder, "nix.md"), """
      ---
      name: nix-workflow
      description: "Format, install, then commit: in that order"
      metadata:
        type: feedback
      ---

      Format first.
      """)

      File.write!(Path.join(folder, "token.md"), """
      ---
      name: token
      description: A token
      metadata:
        type: reference
      ---

      GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz1234
      """)

      File.write!(Path.join(folder, "plain.md"), "No front matter.")

      File.write!(Path.join(folder, "MEMORY.md"), """
      - [User profile](user-profile.md) — who the user is
      """)

      File.mkdir_p!(Path.join([claude, "projects", "-empty", "memory"]))

      %{folder: folder}
    end

    test "Claude Code's memory folders with memories in them are found", %{folder: folder} do
      assert [%{path: ^folder, project: "-home-user", count: 4}] = Memory.claude_code_folders()
    end

    test "each memory is copied with its type and marked as imported", %{folder: folder} do
      assert {:ok, %{imported: imported, skipped: skipped}} =
               Memory.import_folder(folder, :joseph)

      assert imported == ["nix.md", "user-profile.md"]
      assert {"token.md", _} = List.keyfind(skipped, "token.md", 0)
      assert {"plain.md", _} = List.keyfind(skipped, "plain.md", 0)

      {:ok, profile} = Memory.read(:joseph, "user-profile.md")
      meta = Memory.meta(profile)
      assert meta["type"] == "user"
      assert meta["source"] == "imported"
      assert meta["imported_from"] == folder
      assert meta["created"]
      refute Map.has_key?(meta, "metadata")
      assert profile =~ "The user runs a small company."

      {:ok, nix} = Memory.read(:joseph, "nix.md")
      assert Memory.meta(nix)["description"] == "Format, install, then commit: in that order"

      index = Memory.index(:joseph)
      assert index =~ "- [User profile](user-profile.md) — who the user is"
      assert index =~ "- [nix-workflow](nix.md) — Format, install, then commit: in that order"
      assert Enum.all?(Memory.list(:joseph), & &1.indexed)

      # A second import skips what is there and leaves the index alone.
      assert {:ok, %{imported: []}} = Memory.import_folder(folder, :joseph)
      assert Memory.index(:joseph) == index

      # The source is not changed.
      assert File.exists?(Path.join(folder, "token.md"))
    end
  end
end
