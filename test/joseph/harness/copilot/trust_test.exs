defmodule Joseph.Harness.Copilot.TrustTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot.Trust

  setup do
    dir =
      Path.join(System.tmp_dir!(), "joseph-copilot-trust-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{config: Path.join(dir, "config.json")}
  end

  test "adds the folder to trustedFolders and keeps the comments and other keys", %{config: file} do
    File.write!(file, """
    // User settings belong in settings.json.
    // This file is managed automatically.
    {
      "firstLaunchAt": "2026-12-12T00:01:58.602Z",
      "trustedFolders": ["/home/someone/project"]
    }
    """)

    assert :ok = Trust.ensure("/var/lib/joseph/workspaces/task", file)
    text = File.read!(file)

    assert text =~
             ~r/\A\/\/ User settings belong in settings.json.\n\/\/ This file is managed automatically.\n\{/

    config = text |> String.split("\n") |> Enum.drop(2) |> Enum.join("\n") |> Jason.decode!()
    assert config["firstLaunchAt"] == "2026-12-12T00:01:58.602Z"

    assert config["trustedFolders"] == [
             "/home/someone/project",
             "/var/lib/joseph/workspaces/task"
           ]

    # The owner alone may read it.
    assert Bitwise.band(File.stat!(file).mode, 0o077) == 0
  end

  test "writes nothing when a person trusted the folder or a parent already", %{config: file} do
    File.write!(file, ~s({"trustedFolders": ["/var/lib/joseph"]}))
    before = File.stat!(file, time: :posix)

    assert :ok = Trust.ensure("/var/lib/joseph/workspaces/x", file)
    assert :ok = Trust.ensure("/var/lib/joseph", file)
    assert File.read!(file) == ~s({"trustedFolders": ["/var/lib/joseph"]})
    assert File.stat!(file, time: :posix).mtime == before.mtime

    # A folder whose name only begins the same is not below it.
    assert :ok = Trust.ensure("/var/lib/josephine", file)

    assert Jason.decode!(File.read!(file))["trustedFolders"] == [
             "/var/lib/joseph",
             "/var/lib/josephine"
           ]
  end

  test "makes the file when there is none", %{config: file} do
    assert :ok = Trust.ensure("/srv/scratch", file)
    assert Jason.decode!(File.read!(file)) == %{"trustedFolders" => ["/srv/scratch"]}
  end

  test "takes out the folders an earlier version trusted, and trusts the task's own", %{
    config: file
  } do
    File.write!(file, ~s({"trustedFolders": ["/home/someone", "/var/lib/joseph/workspaces/"]}))

    assert :ok =
             Trust.ensure("/var/lib/joseph/workspaces/repo/task", file,
               revoke: ["/var/lib/joseph/workspaces", "/var/lib/joseph/scratch"]
             )

    assert Jason.decode!(File.read!(file))["trustedFolders"] == [
             "/home/someone",
             "/var/lib/joseph/workspaces/repo/task"
           ]
  end

  test "release takes the task's own folder out and leaves the rest", %{config: file} do
    File.write!(file, ~s({"trustedFolders": ["/home/someone", "/srv/task", "/srv/task-2"]}))

    assert :ok = Trust.release("/srv/task/", file)
    assert Jason.decode!(File.read!(file))["trustedFolders"] == ["/home/someone", "/srv/task-2"]

    # Nothing to take out: the file is not written.
    before = File.read!(file)
    assert :ok = Trust.release("/srv/other", file)
    assert File.read!(file) == before

    # A folder above it, which a person trusted, stays.
    assert :ok = Trust.release("/home/someone/project", file)
    assert File.read!(file) == before
  end

  test "changes made at the same time are all kept", %{config: file} do
    File.write!(file, ~s({"firstLaunchAt": "x", "trustedFolders": []}))

    1..12
    |> Enum.map(fn n -> Task.async(fn -> Trust.ensure("/srv/task-#{n}", file) end) end)
    |> Enum.each(&assert(Task.await(&1) == :ok))

    config = Jason.decode!(File.read!(file))
    assert config["firstLaunchAt"] == "x"
    assert Enum.sort(config["trustedFolders"]) == Enum.sort(for n <- 1..12, do: "/srv/task-#{n}")

    1..12
    |> Enum.map(fn n -> Task.async(fn -> Trust.release("/srv/task-#{n}", file) end) end)
    |> Enum.each(&assert(Task.await(&1) == :ok))

    assert Jason.decode!(File.read!(file))["trustedFolders"] == []
  end

  test "leaves a file it cannot read alone", %{config: file} do
    File.write!(file, "{not json")
    assert {:error, {:copilot_config, ^file, _}} = Trust.ensure("/srv/scratch", file)
    assert File.read!(file) == "{not json"
  end
end
