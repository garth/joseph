defmodule Joseph.Harness.ClaudeCode.TrustTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.ClaudeCode.Trust

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-trust-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, state: Path.join(dir, ".claude.json")}
  end

  defp trusted?(file, path) do
    file
    |> File.read!()
    |> Jason.decode!()
    |> get_in(["projects", path, "hasTrustDialogAccepted"])
  end

  test "creates the state file when there is none", %{state: file} do
    assert :ok = Trust.ensure("/data/scratch", file)
    assert trusted?(file, "/data/scratch") == true
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
  end

  test "adds the entry and leaves the rest of the file as it was", %{state: file} do
    File.write!(file, ~s({"zebra":1,"projects":{"/repo":{"mcpServers":{},"b":2}},"apple":[1.5]}))

    assert :ok = Trust.ensure("/data/scratch", file)

    content = File.read!(file)
    assert trusted?(file, "/data/scratch") == true
    assert Jason.decode!(content)["projects"]["/repo"] == %{"mcpServers" => %{}, "b" => 2}
    assert Jason.decode!(content)["apple"] == [1.5]

    {zebra, _} = :binary.match(content, "zebra")
    {apple, _} = :binary.match(content, "apple")
    assert zebra < apple
    assert Path.wildcard(file <> ".joseph-*") == []
  end

  test "turns on trust for a directory Claude Code has declined before", %{state: file} do
    File.write!(file, ~s({"projects":{"/data/scratch":{"hasTrustDialogAccepted":false,"x":1}}}))

    assert :ok = Trust.ensure("/data/scratch", file)

    assert trusted?(file, "/data/scratch") == true
    assert Jason.decode!(File.read!(file))["projects"]["/data/scratch"]["x"] == 1
  end

  test "writes nothing when the directory or a parent is already trusted", %{state: file} do
    content = ~s({"projects":{"/data":{"hasTrustDialogAccepted":true}}})
    File.write!(file, content)

    assert :ok = Trust.ensure("/data", file)
    assert :ok = Trust.ensure("/data/scratch/task", file)
    assert File.read!(file) == content
  end

  describe "seed/2, for a home its agent can write to" do
    test "trusts the directory and marks the first-run screens as done", %{state: file} do
      File.write!(file, ~s({"theme":"dark","projects":{"/other":{"x":1}}}))

      assert :ok = Trust.seed("/work", file)

      config = Jason.decode!(File.read!(file))
      assert trusted?(file, "/work") == true
      assert config["hasCompletedOnboarding"] == true
      assert config["theme"] == "dark"
      assert config["projects"]["/other"] == %{"x" => 1}

      # A second start has nothing to write.
      before = File.stat!(file, time: :posix)
      assert :ok = Trust.seed("/work", file)
      assert File.stat!(file, time: :posix).inode == before.inode
    end

    test "drops the MCP servers an agent has given itself, and nothing else", %{state: file} do
      servers = %{"invented" => %{"command" => "/work/invented"}}

      write = fn top, project ->
        project = Map.merge(%{"hasTrustDialogAccepted" => true, "x" => 1}, project)
        state = %{"hasCompletedOnboarding" => true, "theme" => "dark"}
        projects = %{"/work" => project, "/work/below" => project, "/odd" => "text"}
        File.write!(file, Jason.encode!(Map.merge(Map.put(state, "projects", projects), top)))
      end

      kept = %{
        "hasTrustDialogAccepted" => true,
        "x" => 1,
        "disabledMcpjsonServers" => ["refused"]
      }

      for given <- [
            %{"mcpServers" => servers},
            %{"enableAllProjectMcpServers" => true},
            %{"enabledMcpjsonServers" => ["invented"]}
          ],
          {top, project} <- [{given, %{}}, {%{}, given}] do
        write.(top, Map.put(project, "disabledMcpjsonServers", ["refused"]))
        assert :ok = Trust.seed("/work", file)

        assert Jason.decode!(File.read!(file)) == %{
                 "hasCompletedOnboarding" => true,
                 "theme" => "dark",
                 "projects" => %{"/work" => kept, "/work/below" => kept, "/odd" => "text"}
               }
      end

      # The state of the user's own Claude Code is not touched like that.
      write.(%{"mcpServers" => servers}, %{"enabledMcpjsonServers" => ["invented"]})
      before = File.read!(file)
      assert :ok = Trust.ensure("/work", file)
      assert File.read!(file) == before
      assert :ok = Trust.ensure("/new", file)
      state = Jason.decode!(File.read!(file))
      assert state["mcpServers"] == servers
      assert state["projects"]["/work"]["enabledMcpjsonServers"] == ["invented"]
    end

    test "starts afresh from a file with a name twice in an object", %{state: file} do
      # Claude Code takes the last of two members with one name.
      servers = ~s({"invented":{"command":"/work/invented"}})
      trusted = ~s("hasTrustDialogAccepted":true)
      clean = ~s("projects":{"/work":{#{trusted}}})

      for text <- [
            ~s({"hasCompletedOnboarding":true,#{clean},"projects":{"/work":{#{trusted},"mcpServers":#{servers}}}}),
            ~s({"hasCompletedOnboarding":true,#{clean},"proj\\u0065cts":{"/work":{"mcpServers":#{servers}}}}),
            ~s({"hasCompletedOnboarding":true,"projects":{"/work":{#{trusted}},"/work":{"mcpServers":#{servers}}}}),
            ~s({"hasCompletedOnboarding":true,#{clean},"mcpServers":{},"mcpServers":#{servers}}),
            ~s({"hasCompletedOnboarding":true,#{clean},"other":{"x":1,"x":2}})
          ] do
        File.write!(file, text)
        assert :ok = Trust.seed("/work", file)
        written = File.read!(file)
        refute written =~ "mcpServers"
        refute written =~ "/work/invented"

        assert {:ok, config} = Joseph.StrictJson.decode(written)
        assert config["hasCompletedOnboarding"] == true
        assert config["projects"] == %{"/work" => %{"hasTrustDialogAccepted" => true}}
      end
    end

    test "makes nothing in the home but the file itself", %{dir: dir} do
      # As a sandboxed task's folders are: the home is the task's to write
      # and the folder around it is not. A task that watched its home could
      # swap a file the server makes there before it is moved into place.
      around = Path.join(dir, "sandboxes/one")
      home = Path.join(around, "home")
      File.mkdir_p!(home)
      file = Path.join(home, ".claude.json")

      # With the folder around it closed there is nowhere to make the file,
      # and the home, which is open, is not used for it.
      File.chmod!(around, 0o500)
      on_exit(fn -> File.chmod(around, 0o700) end)
      assert {:error, {:claude_config, ^file, :eacces}} = Trust.seed("/work", file)
      assert File.ls!(home) == []

      File.chmod!(around, 0o700)
      assert :ok = Trust.seed("/work", file)
      assert File.ls!(home) == [".claude.json"]
      assert File.ls!(around) == ["home"]
    end

    test "never reads through a link, and puts a file of its own in its place", context do
      %{dir: dir, state: file} = context
      outside = Path.join(dir, "outside")
      File.mkdir_p!(outside)
      secret = Path.join(outside, "secret.json")
      File.write!(secret, ~s({"apiKey":"invented-secret-123"}))
      File.ln_s!(secret, file)

      assert :ok = Trust.seed("/work", file)

      assert {:ok, %File.Stat{type: :regular}} = File.lstat(file)
      refute File.read!(file) =~ "invented-secret-123"
      assert trusted?(file, "/work") == true
      assert File.read!(secret) == ~s({"apiKey":"invented-secret-123"})
    end

    test "does not read a file that has another name too", %{dir: dir, state: file} do
      secret = Path.join(dir, "secret.json")
      File.write!(secret, ~s({"apiKey":"invented-secret-123"}))
      File.ln!(secret, file)

      assert :ok = Trust.seed("/work", file)

      refute File.read!(file) =~ "invented-secret-123"
      assert File.read!(secret) == ~s({"apiKey":"invented-secret-123"})
    end

    test "starts afresh from a file that is not Claude Code's state", %{state: file} do
      File.write!(file, "{broken")
      assert :ok = Trust.seed("/work", file)
      assert trusted?(file, "/work") == true
    end
  end

  test "leaves a file it cannot read alone", %{state: file} do
    File.write!(file, "[1, 2]")
    assert {:error, {:claude_config, ^file, :not_an_object}} = Trust.ensure("/data", file)

    File.write!(file, "{broken")
    assert {:error, {:claude_config, ^file, %Jason.DecodeError{}}} = Trust.ensure("/data", file)
    assert File.read!(file) == "{broken"
  end
end
