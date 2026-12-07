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

  test "leaves a file it cannot read alone", %{state: file} do
    File.write!(file, "[1, 2]")
    assert {:error, {:claude_config, ^file, :not_an_object}} = Trust.ensure("/data", file)

    File.write!(file, "{broken")
    assert {:error, {:claude_config, ^file, %Jason.DecodeError{}}} = Trust.ensure("/data", file)
    assert File.read!(file) == "{broken"
  end
end
