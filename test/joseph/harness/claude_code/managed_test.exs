defmodule Joseph.Harness.ClaudeCode.ManagedTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Joseph.Harness.ClaudeCode.Managed

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-managed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "managed-settings.d"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp write(dir, name, data), do: File.write!(Path.join(dir, name), Jason.encode!(data))

  # Whether the guard's warning was written, for a launch that goes ahead.
  defp warned?(dir) do
    log = capture_log(fn -> assert Managed.check(dir) == :ok end)
    log =~ "guard for mods"
  end

  test "warns where nothing loads Claude Code's guard", %{dir: dir} do
    assert warned?(Path.join(dir, "none"))
    assert warned?(dir)

    # A list of mods that leaves the guard out takes it away.
    write(dir, "managed-settings.json", %{prependPlugins: []})
    assert warned?(dir)
  end

  test "is content once the guard is loaded", %{dir: dir} do
    write(dir, "managed-settings.d/50-joseph.json", %{prependPlugins: ["sec-default@builtin"]})
    refute warned?(dir)

    # Any managed settings load it, if they say nothing of it.
    File.rm!(Path.join(dir, "managed-settings.d/50-joseph.json"))
    write(dir, "managed-settings.json", %{cleanupPeriodDays: 30})
    refute warned?(dir)
  end

  test "refuses settings that switch the gate off, the last file winning", %{dir: dir} do
    write(dir, "managed-settings.json", %{allowManagedHooksOnly: true})
    assert {:error, {:gate_off, [problem]}} = Managed.check(dir)
    assert problem =~ "allowManagedHooksOnly"

    write(dir, "managed-settings.d/10-on.json", %{allowManagedHooksOnly: false})
    refute warned?(dir)

    write(dir, "managed-settings.d/20-off.json", %{disableAllHooks: true})
    assert {:error, {:gate_off, [problem]}} = Managed.check(dir)
    assert problem =~ "disableAllHooks"
  end

  test "refuses settings it cannot read", %{dir: dir} do
    File.write!(Path.join(dir, "managed-settings.json"), "{")
    assert {:error, {:gate_off, [problem]}} = Managed.check(dir)
    assert problem =~ "cannot be read"
  end
end
