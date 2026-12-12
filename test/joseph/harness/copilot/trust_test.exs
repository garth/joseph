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

    assert :ok = Trust.ensure("/var/lib/joseph/workspaces", file)
    text = File.read!(file)

    assert text =~
             ~r/\A\/\/ User settings belong in settings.json.\n\/\/ This file is managed automatically.\n\{/

    config = text |> String.split("\n") |> Enum.drop(2) |> Enum.join("\n") |> Jason.decode!()
    assert config["firstLaunchAt"] == "2026-12-12T00:01:58.602Z"
    assert config["trustedFolders"] == ["/home/someone/project", "/var/lib/joseph/workspaces"]

    # The owner alone may read it.
    assert Bitwise.band(File.stat!(file).mode, 0o077) == 0
  end

  test "writes nothing when the folder or a parent is trusted already", %{config: file} do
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

  test "leaves a file it cannot read alone", %{config: file} do
    File.write!(file, "{not json")
    assert {:error, {:copilot_config, ^file, _}} = Trust.ensure("/srv/scratch", file)
    assert File.read!(file) == "{not json"
  end
end
