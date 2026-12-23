defmodule Joseph.MCP.MemoryToolsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.MemoryTools
  alias Joseph.MCP.Protocol
  alias Joseph.Memory
  alias Joseph.Sessions
  alias Joseph.Workspaces.Workspace

  @memory """
  ---
  name: tests
  description: The tests need tmux
  type: project
  source: user
  ---

  The tests tagged tmux need tmux installed.
  """

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-memtool-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders,
      coordinator: Path.join(root, "coordinator"),
      repos: Path.join(root, "repos")
    )

    repos = Application.get_env(:joseph, :repos)
    Application.put_env(:joseph, :repos, %{"app" => Path.join(root, "app")})

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)

      if repos,
        do: Application.put_env(:joseph, :repos, repos),
        else: Application.delete_env(:joseph, :repos)

      File.rm_rf!(root)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    workspace = Repo.insert!(%Workspace{type: "repo", repo: "app", branch: "b", path: root})

    on_repo =
      running_session(%{parent_id: coordinator.id, workspace_id: workspace.id, name: "on-repo"})

    elsewhere = running_session(%{parent_id: coordinator.id, name: "elsewhere"})
    %{coordinator: coordinator, on_repo: on_repo, elsewhere: elsewhere, root: root}
  end

  defp rpc(caller, method, params) do
    %{jsonrpc: "2.0", id: 1, method: method, params: params}
    |> Jason.encode!()
    |> Protocol.handle_line(caller)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end

  defp tool_names(caller) do
    %{"result" => %{"tools" => tools}} = rpc(caller, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  defp memory(caller, args) do
    case rpc(caller, "tools/call", %{name: "memory", arguments: args}) do
      %{"result" => %{"isError" => false, "structuredContent" => %{"result" => text}}} ->
        {:ok, text}

      %{"result" => %{"isError" => true, "structuredContent" => %{"error" => message}}} ->
        {:error, message}

      other ->
        other
    end
  end

  # First review of PR #241, L4: a file written by hand, under older
  # rules or restored from a backup, was read back raw.
  test "a memory file with a secret in it is read masked", ctx do
    File.mkdir_p!(Memory.dir(:joseph))
    File.write!(Path.join(Memory.dir(:joseph), "deploys.md"), @memory <> "pwd: swordfish\n")

    assert {:ok, text} = memory(ctx.coordinator, %{command: "view", path: "/memories/deploys.md"})
    assert text =~ "The tests tagged tmux need tmux installed."
    refute text =~ "swordfish"
  end

  # R3: the file was cut to its range and its lines numbered before the
  # masking, which then saw neither the key's BEGIN line nor a name at the
  # start of its line.
  test "a memory file is masked before its range is cut and its lines numbered", ctx do
    key =
      "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEF\nq7Lw2Zr9Xk4Tn8Vb3Mc6Jd1Hs5Gf\n" <>
        "Yp0Ru7We2Qa9Zx4Cv8Bn3Mk6Lj1H\n-----END PRIVATE KEY-----\n"

    File.mkdir_p!(Memory.dir(:joseph))

    view = fn content, args ->
      File.write!(Path.join(Memory.dir(:joseph), "deploys.md"), content)
      args = Map.merge(%{command: "view", path: "/memories/deploys.md"}, args)
      assert {:ok, text} = memory(ctx.coordinator, args)
      text
    end

    for range <- [[1, 8], [2, 3], [3, 3], [3, 4], [4, -1]] do
      text = view.("deploys\n" <> key <> "the end", %{view_range: range})
      refute text =~ ~r/MIIEvQ|q7Lw2Z|Yp0Ru7/, inspect(range)
    end

    # The lines after a secret of several lines are numbered as they are
    # in the masked text.
    assert view.("deploys\n" <> key <> "the end", %{view_range: [2, 3]}) =~
             "     2\t[private key redacted]\n     3\tthe end"

    for content <- [
          "pass: kq8zR2m1xx",
          "password: |\n  kq8zR2m1xx\nport: 1",
          "- name: DB_PASSWORD\n  value: kq8zR2m1xx",
          "Password:\nkq8zR2m1xx"
        ] do
      refute view.(content, %{}) =~ "kq8zR2m1xx", content
    end

    assert view.("pass: kq8zR2m1xx\nport: 1", %{}) =~ "     1\tpass: [redacted]\n     2\tport: 1"
  end

  describe "who has it" do
    test "Joseph and a worker on a repository; not a worker elsewhere", ctx do
      assert "memory" in tool_names(ctx.coordinator)
      assert "memory" in tool_names(ctx.on_repo)
      refute "memory" in tool_names(ctx.elsewhere)

      assert %{"error" => %{"code" => -32_602}} =
               rpc(ctx.elsewhere, "tools/call", %{
                 name: "memory",
                 arguments: %{command: "view", path: "/memories"}
               })
    end

    test "nobody while memory is off", ctx do
      Memory.put_enabled(false)
      refute "memory" in tool_names(ctx.coordinator)
      refute "memory" in tool_names(ctx.on_repo)
    end

    test "a worker's tool has view alone" do
      [tool] =
        Joseph.MCP.MemoryTools.definitions() |> Enum.filter(&(:worker in &1.roles))

      assert tool.inputSchema.properties.command.enum == ["view"]
    end
  end

  describe "Joseph's commands" do
    test "create, view, str_replace, insert, rename and delete", %{coordinator: c} do
      assert {:ok, text} =
               memory(c, %{command: "create", path: "/memories/tests.md", file_text: @memory})

      assert text =~ "File created: /memories/tests.md."
      assert text =~ "not in the index yet"

      assert {:ok, _} =
               memory(c, %{
                 command: "create",
                 path: "/memories/MEMORY.md",
                 file_text: "- [Tests](tests.md) — tmux\n"
               })

      assert {:ok, listing} = memory(c, %{command: "view", path: "/memories"})
      assert listing =~ "tests.md [project, user] The tests need tmux"
      refute listing =~ "not in the index"

      assert {:ok, shown} = memory(c, %{command: "view", path: "/memories/tests.md"})
      assert shown =~ "     2\tname: tests"

      assert {:ok, range} =
               memory(c, %{command: "view", path: "/memories/tests.md", view_range: [2, 3]})

      assert range =~ "name: tests"
      refute range =~ "type: project"

      assert {:ok, _} =
               memory(c, %{
                 command: "str_replace",
                 path: "/memories/tests.md",
                 old_str: "need tmux installed",
                 new_str: "need tmux 3.4 or later"
               })

      assert {:error, message} =
               memory(c, %{
                 command: "str_replace",
                 path: "/memories/tests.md",
                 old_str: "nowhere to be found",
                 new_str: "x"
               })

      assert message =~ "not found"

      assert {:ok, _} =
               memory(c, %{
                 command: "insert",
                 path: "/memories/MEMORY.md",
                 insert_line: 0,
                 insert_text: "# Memory"
               })

      assert Memory.index(:joseph) =~ ~r/\A# Memory\n- \[Tests\]/

      assert {:ok, _} =
               memory(c, %{
                 command: "rename",
                 old_path: "/memories/tests.md",
                 new_path: "/memories/repos/app/tests.md"
               })

      {:ok, moved} = Memory.read({:repo, "app"}, "tests.md")
      assert moved =~ "tmux 3.4 or later"

      assert {:ok, repos} = memory(c, %{command: "view", path: "/memories/repos"})
      assert repos =~ "/memories/repos/app (1 memory)"

      assert {:ok, deleted} =
               memory(c, %{command: "delete", path: "/memories/repos/app/tests.md"})

      assert deleted =~ "File deleted"
      assert Memory.files({:repo, "app"}) == []

      types = c.id |> Sessions.list_events() |> Enum.map(& &1.type)
      assert Enum.count(types, &(&1 == "memory_changed")) == 6
    end

    test "a change let in just before the conversation ended is not made", %{coordinator: c} do
      {:ok, _} = memory(c, %{command: "create", path: "/memories/tests.md", file_text: @memory})
      {:ok, closed} = Sessions.cancel(c.id, %{sender: "user", reason: "new conversation"})
      events = Sessions.list_events(c.id)

      # Past the check at the tool's entry, as a reset comes.
      for args <- [
            %{"command" => "create", "path" => "/memories/other.md", "file_text" => @memory},
            %{
              "command" => "str_replace",
              "path" => "/memories/tests.md",
              "old_str" => "need tmux",
              "new_str" => "need screen"
            },
            %{"command" => "delete", "path" => "/memories/tests.md"}
          ] do
        assert {:error, message} = MemoryTools.run(closed, :coordinator, args)
        assert message =~ "conversation has ended"
      end

      refute Memory.exists?(:joseph, "other.md")
      assert {:ok, content} = Memory.read(:joseph, "tests.md")
      assert content =~ "need tmux"
      assert Sessions.list_events(c.id) == events
    end

    test "paths that would leave the memory folders are refused", %{coordinator: c, root: root} do
      for path <- [
            "/memories/../secret.md",
            "/etc/passwd",
            "/memories/a/b/c/d.md",
            "/memories/repos/../../x.md",
            "/memories/%2e%2e/x.md",
            "/memories/.hidden.md",
            "/memories/x.sh"
          ] do
        assert {:error, _} =
                 memory(c, %{command: "create", path: path, file_text: @memory}),
               "#{path} was not refused"
      end

      refute File.exists?(Path.join(root, "secret.md"))
      assert Memory.files(:joseph) == []
    end

    test "a memory without its front matter, or with a secret, is refused", %{coordinator: c} do
      assert {:error, message} =
               memory(c, %{command: "create", path: "/memories/a.md", file_text: "a fact"})

      assert message =~ "not a valid memory"

      assert {:error, message} =
               memory(c, %{
                 command: "create",
                 path: "/memories/a.md",
                 file_text: @memory <> "api_key: sk-ant-abcdefghijklmnopqrstuvwxyz"
               })

      assert message =~ "secrets are never kept"
    end
  end

  describe "a worker on a repository" do
    test "views its repository's memory at /memories and cannot change it", ctx do
      {:ok, _} = Memory.write({:repo, "app"}, "tests.md", @memory)
      {:ok, _} = Memory.write(:joseph, "private.md", @memory)

      assert {:ok, listing} = memory(ctx.on_repo, %{command: "view", path: "/memories"})
      assert listing =~ "tests.md"
      refute listing =~ "private.md"

      assert {:ok, shown} = memory(ctx.on_repo, %{command: "view", path: "/memories/tests.md"})
      assert shown =~ "tmux"

      assert {:error, _} =
               memory(ctx.on_repo, %{command: "view", path: "/memories/private.md"})

      assert {:error, _} =
               memory(ctx.on_repo, %{command: "view", path: "/memories/repos/app/tests.md"})

      assert {:error, message} =
               memory(ctx.on_repo, %{
                 command: "create",
                 path: "/memories/x.md",
                 file_text: @memory
               })

      assert message =~ "only command"
      assert Memory.files({:repo, "app"}) == ["tests.md"]
    end
  end
end
