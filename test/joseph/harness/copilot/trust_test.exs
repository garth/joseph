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

  defp folders(file), do: Jason.decode!(strip(File.read!(file)))["trustedFolders"]

  defp strip(text),
    do: text |> String.split("\n") |> Enum.reject(&(&1 =~ ~r/^\s*\/\//)) |> Enum.join("\n")

  defp ledger(file), do: file |> Trust.ledger_file() |> File.read!() |> Jason.decode!()

  test "adds the folder to trustedFolders and keeps the comments and other keys", %{config: file} do
    File.write!(file, """
    // User settings belong in settings.json.
    // This file is managed automatically.
    {
      "firstLaunchAt": "2026-12-12T00:01:58.602Z",
      "trustedFolders": ["/home/someone/project"]
    }
    """)

    assert :ok = Trust.acquire("/var/lib/joseph/workspaces/task", "s1", file)
    text = File.read!(file)

    assert text =~
             ~r/\A\/\/ User settings belong in settings.json.\n\/\/ This file is managed automatically.\n\{/

    config = Jason.decode!(strip(text))
    assert config["firstLaunchAt"] == "2026-12-12T00:01:58.602Z"

    assert config["trustedFolders"] == [
             "/home/someone/project",
             "/var/lib/joseph/workspaces/task"
           ]

    # The ledger beside it says the entry is Joseph's, and who holds it.
    assert ledger(file)["folders"] == %{"/var/lib/joseph/workspaces/task" => ["s1"]}

    # The owner alone may read either.
    assert Bitwise.band(File.stat!(file).mode, 0o077) == 0
    assert Bitwise.band(File.stat!(Trust.ledger_file(file)).mode, 0o077) == 0
  end

  test "adds nothing, and later takes nothing out, where a person trusted the folder or a parent",
       %{config: file} do
    File.write!(file, ~s({"trustedFolders": ["/var/lib/joseph", "/srv/task"]}))
    before = File.stat!(file, time: :posix)

    assert :ok = Trust.acquire("/var/lib/joseph/workspaces/x", "s1", file)
    assert :ok = Trust.acquire("/var/lib/joseph", "s1", file)
    assert :ok = Trust.acquire("/srv/task/", "s2", file)
    assert File.read!(file) == ~s({"trustedFolders": ["/var/lib/joseph", "/srv/task"]})
    assert File.stat!(file, time: :posix).mtime == before.mtime
    assert ledger(file)["folders"] == %{}

    # The entries are the person's, so letting go takes none out.
    assert :ok = Trust.release("s1", file)
    assert :ok = Trust.release("s2", file)
    assert folders(file) == ["/var/lib/joseph", "/srv/task"]

    # A folder whose name only begins the same is not below it.
    assert :ok = Trust.acquire("/var/lib/josephine", "s3", file)
    assert folders(file) == ["/var/lib/joseph", "/srv/task", "/var/lib/josephine"]
  end

  test "makes the file when there is none, and leaves none to make on release", %{config: file} do
    assert :ok = Trust.release("s1", file)
    refute File.exists?(file)
    refute File.exists?(Trust.ledger_file(file))

    assert :ok = Trust.acquire("/srv/scratch", "s1", file)
    assert Jason.decode!(File.read!(file)) == %{"trustedFolders" => ["/srv/scratch"]}
  end

  test "takes out the folders an earlier version trusted, once", %{config: file} do
    File.write!(file, ~s({"trustedFolders": ["/home/someone", "/var/lib/joseph/workspaces/"]}))
    legacy = ["/var/lib/joseph/workspaces", "/var/lib/joseph/scratch"]

    assert :ok = Trust.acquire("/var/lib/joseph/workspaces/repo/task", "s1", file, legacy: legacy)

    assert folders(file) == ["/home/someone", "/var/lib/joseph/workspaces/repo/task"]

    # A person who trusts the folder afterwards keeps it.
    :ok = Trust.release("s1", file)
    File.write!(file, ~s({"trustedFolders": ["/home/someone", "/var/lib/joseph/scratch"]}))
    assert :ok = Trust.acquire("/var/lib/joseph/scratch/x", "s2", file, legacy: legacy)
    assert folders(file) == ["/home/someone", "/var/lib/joseph/scratch"]
  end

  test "a folder stays while any session holding it may need it", %{config: file} do
    assert :ok = Trust.acquire("/srv/task", "a", file)
    assert :ok = Trust.acquire("/srv/task", "b", file)
    assert ledger(file)["folders"] == %{"/srv/task" => ["a", "b"]}

    # b has not started its agent yet, but is still open, so it counts.
    assert :ok = Trust.release("a", file, alive?: &(&1 == "b"))
    assert folders(file) == ["/srv/task"]

    assert :ok = Trust.release("b", file)
    assert folders(file) == []
    assert ledger(file)["folders"] == %{}
  end

  test "holders that have gone are let go of at the next change", %{config: file} do
    # As after a restart of the machine: the session never let go.
    assert :ok = Trust.acquire("/srv/old", "gone", file)
    assert :ok = Trust.acquire("/srv/new", "b", file, alive?: &(&1 != "gone"))
    assert folders(file) == ["/srv/new"]
    assert ledger(file)["folders"] == %{"/srv/new" => ["b"]}
  end

  test "a folder whose release failed is still Joseph's to take out later", %{config: file} do
    dir = Path.dirname(file)
    assert :ok = Trust.acquire("/srv/task", "a", file)

    File.chmod!(dir, 0o500)
    assert {:error, _} = Trust.release("a", file)
    File.chmod!(dir, 0o700)

    assert folders(file) == ["/srv/task"]
    assert ledger(file)["folders"] == %{"/srv/task" => ["a"]}

    assert :ok = Trust.release("a", file)
    assert folders(file) == []
  end

  test "changes made at the same time are all kept", %{config: file} do
    File.write!(file, ~s({"firstLaunchAt": "x", "trustedFolders": []}))

    1..12
    |> Enum.map(fn n -> Task.async(fn -> Trust.acquire("/srv/task-#{n}", "s#{n}", file) end) end)
    |> Enum.each(&assert(Task.await(&1) == :ok))

    config = Jason.decode!(File.read!(file))
    assert config["firstLaunchAt"] == "x"
    assert Enum.sort(config["trustedFolders"]) == Enum.sort(for n <- 1..12, do: "/srv/task-#{n}")

    1..12
    |> Enum.map(fn n -> Task.async(fn -> Trust.release("s#{n}", file) end) end)
    |> Enum.each(&assert(Task.await(&1) == :ok))

    assert folders(file) == []
  end

  test "leaves a file it cannot read alone", %{config: file} do
    File.write!(file, "{not json")
    assert {:error, {:copilot_config, ^file, _}} = Trust.acquire("/srv/scratch", "s1", file)
    assert File.read!(file) == "{not json"
  end
end
