defmodule Joseph.Editor.GuardTest do
  # The guard is one process for the whole server, and its hold is kept
  # outside it, so these tests cannot run beside others that use the editor.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  alias Joseph.Editor.Guard
  alias Joseph.EditorUpstream

  setup do
    socket = EditorUpstream.start()
    file = Path.join(System.tmp_dir!(), "ed-restart-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(file) end)
    EditorUpstream.configure(socket, restart_file: file, restart_poll: 10, restart_again: 60)

    %{socket: socket, restart_file: file}
  end

  defp wait_until(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  test "with no editor running there is nothing to restart", %{restart_file: file} do
    EditorUpstream.configure(nil, restart_file: file)
    assert Guard.restart() == :none
    refute Guard.held?()
    refute File.exists?(file)

    EditorUpstream.configure(Path.join(System.tmp_dir!(), "ed-nobody.sock"), restart_file: file)
    assert Guard.restart() == :none
    refute Guard.held?()
    refute File.exists?(file)
  end

  test "a restart shuts the editor, tells its browsers and asks for the restart", %{
    socket: socket,
    restart_file: file
  } do
    Guard.subscribe()
    refute Guard.held?()

    capture_log(fn -> assert Guard.restart() == :asked end)

    assert Guard.held?()
    assert_received {:editor, :restarting}
    assert {:ok, _when} = File.read(file)

    # The old editor is still there, so the hold stands.
    Process.sleep(40)
    assert Guard.held?()

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "an editor that does not restart is asked again, and stays shut", %{restart_file: file} do
    capture_log(fn -> assert Guard.restart() == :asked end)
    File.rm!(file)

    log =
      capture_log(fn ->
        wait_until(fn -> File.exists?(file) end)
      end)

    assert log =~ "still not restarted"
    assert Guard.held?()
  end

  test "an editor whose socket goes and comes back has restarted", %{socket: socket} do
    capture_log(fn -> assert Guard.restart() == :asked end)

    capture_log(fn ->
      EditorUpstream.stop()
      File.rm!(socket)
      # Seen gone, it is still shut: there is no editor to open.
      Process.sleep(40)
      assert Guard.held?()

      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "with no way to ask for a restart the editor stays shut until it is restarted", %{
    socket: socket
  } do
    EditorUpstream.configure(socket, restart_poll: 10)

    log = capture_log(fn -> assert Guard.restart() == :asked end)
    assert log =~ "no restart file is set"

    Process.sleep(40)
    assert Guard.held?()

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "the hold outlives a crash of the guard", %{socket: socket} do
    capture_log(fn -> assert Guard.restart() == :asked end)

    pid = Process.whereis(Guard)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert Guard.held?()
    wait_until(fn -> is_pid(Process.whereis(Guard)) end)
    Process.sleep(40)
    assert Guard.held?()

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "a second logout while the first restart is awaited restarts what is there then", %{
    socket: socket
  } do
    capture_log(fn ->
      assert Guard.restart() == :asked
      EditorUpstream.restart(socket)
      # Before the guard has looked, another device is logged out: the new
      # editor is the one to end now.
      assert Guard.restart() == :asked
      Process.sleep(40)
      assert Guard.held?()

      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "logging a device out restarts the editor" do
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    {:ok, device, _token} = Joseph.Auth.redeem_login_link(token, "Test browser")

    refute Guard.held?()
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
    assert Guard.held?()

    # A device that was already logged out restarts nothing.
    Guard.reset()
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
    refute Guard.held?()
  end
end
