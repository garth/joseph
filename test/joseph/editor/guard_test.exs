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

  # A file for `run_file:`, holding `id`, as the editor's unit writes one.
  defp run_file(id) do
    file = Path.join(System.tmp_dir!(), "ed-run-#{System.unique_integer([:positive])}")
    File.write!(file, id <> "\n")
    on_exit(fn -> File.rm(file) end)
    file
  end

  test "with no editor configured there is nothing to restart", %{restart_file: file} do
    EditorUpstream.configure(nil, restart_file: file)
    assert Guard.restart() == :none
    refute Guard.held?()
    refute File.exists?(file)
  end

  # A terminal can remove the editor's socket and leave the editor, and
  # itself, running. With no socket to see, a logout once restarted
  # nothing and closed nothing.
  test "an editor whose socket is not there is shut and restarted all the same", %{
    socket: socket,
    restart_file: file
  } do
    Guard.subscribe()
    File.rename!(socket, socket <> ".hidden")
    on_exit(fn -> File.rm(socket <> ".hidden") end)
    assert Guard.identity() == nil

    capture_log(fn -> assert Guard.restart() == :asked end)
    assert Guard.held?()
    assert_received {:editor, :restarting}
    assert File.exists?(file)

    # The first editor to be seen may be the old one, so it is not taken
    # for a restart: it is the one to end, and the restart is asked for
    # again.
    File.rm!(file)

    log =
      capture_log(fn ->
        File.rename!(socket <> ".hidden", socket)
        wait_until(fn -> File.exists?(file) end)
        Process.sleep(40)
      end)

    assert log =~ "its run unknown"
    assert Guard.held?()

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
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

  test "an editor whose socket goes and comes back as another has restarted", %{socket: socket} do
    capture_log(fn -> assert Guard.restart() == :asked end)

    capture_log(fn ->
      EditorUpstream.stop()
      # Kept under another name, so the new socket cannot be given its inode.
      File.rename!(socket, socket <> ".old")
      # Seen gone, it is still shut: there is no editor to open.
      Process.sleep(40)
      assert Guard.held?()

      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  # Any failure to read the identity once counted as the editor having
  # gone, and whatever was seen next then opened it, the same run included.
  test "a run that cannot be told for a while and is then the same has not restarted", %{
    socket: socket,
    restart_file: restart
  } do
    run = run_file("0123456789abcdef0123456789abcdef")
    EditorUpstream.configure(socket, restart_file: restart, run_file: run, restart_poll: 10)
    assert Guard.identity() == "run:0123456789abcdef0123456789abcdef"

    capture_log(fn ->
      assert Guard.restart() == :asked

      File.rename!(run, run <> ".away")
      assert Guard.identity() == nil
      Process.sleep(40)
      assert Guard.held?()

      File.rename!(run <> ".away", run)
      Process.sleep(40)
      assert Guard.held?()

      # Nor is a run file that holds nothing, or no ID, a restart.
      for contents <- ["", "\n", "two words\n", String.duplicate("a", 300)] do
        File.write!(run, contents)
        assert Guard.identity() == nil
        Process.sleep(30)
        assert Guard.held?()
      end

      File.write!(run, "fedcba9876543210fedcba9876543210\n")
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  # The socket's change time is all a server with no run file has to go
  # by, and a process of the server's user can change it. With a run
  # file, nothing that happens to the socket passes for a restart.
  test "with a run file, a socket that changes is not a restart", %{
    socket: socket,
    restart_file: restart
  } do
    run = run_file("run-one")
    EditorUpstream.configure(socket, restart_file: restart, run_file: run, restart_poll: 10)

    capture_log(fn ->
      assert Guard.restart() == :asked

      # Another socket in its place, as a terminal could put one.
      EditorUpstream.restart(socket)
      File.chmod!(socket, 0o600)
      Process.sleep(60)
      assert Guard.held?()

      # A new run is not open until it listens.
      File.rename!(socket, socket <> ".starting")
      File.write!(run, "run-two\n")
      Process.sleep(60)
      assert Guard.held?()

      File.rename!(socket <> ".starting", socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "a hold taken with one way of telling runs is not let go by the other", %{
    socket: socket,
    restart_file: restart
  } do
    capture_log(fn ->
      assert Guard.restart() == :asked
      assert "socket:" <> _ = Guard.identity()

      # The server now has a run file. Its run is not the socket's "other
      # run": it may be the same editor, so it is the one to end.
      run = run_file("run-one")
      EditorUpstream.configure(socket, restart_file: restart, run_file: run, restart_poll: 10)
      File.rm!(restart)
      wait_until(fn -> File.exists?(restart) end)
      Process.sleep(40)
      assert Guard.held?()

      File.write!(run, "run-two\n")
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

  # Finding A of the second review of PR 181: the hold was kept only in
  # this run of the server, so with the editor not restarted (no unit to
  # do it, or one that failed), restarting the server opened the editor
  # again with the logged-out device's terminals still running in it.
  test "the hold outlives the server, which asks for the restart again", %{
    socket: socket,
    restart_file: file
  } do
    capture_log(fn -> assert Guard.restart() == :asked end)
    File.rm!(file)

    # The server stops and starts: what it kept in memory is gone.
    log =
      capture_log(fn ->
        Guard.forget()
        assert Guard.held?()
        wait_until(fn -> File.exists?(file) end)
      end)

    assert log =~ "since before the server started"
    Process.sleep(40)
    assert Guard.held?()

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)

    # And once let go, it is let go for the next run of the server too.
    Guard.forget()
    refute Guard.held?()
  end

  test "the hold is kept in the file the configuration names", %{
    socket: socket,
    restart_file: restart
  } do
    hold = Path.join(System.tmp_dir!(), "ed-hold-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(hold) end)
    EditorUpstream.configure(socket, restart_file: restart, hold_file: hold, restart_poll: 10)

    refute File.exists?(hold)
    capture_log(fn -> assert Guard.restart() == :asked end)
    assert File.read!(hold) == Guard.identity() <> "\n"
    assert Bitwise.band(File.stat!(hold).mode, 0o777) == 0o600

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)

    refute File.exists?(hold)
  end

  # The two places the hold is kept in, both in a folder of the test's.
  defp hold_files do
    dir = Path.join(System.tmp_dir!(), "ed-holds-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {Path.join(dir, "run/hold"), Path.join(dir, "data/hold")}
  end

  # The runtime location out of order: the logout went through, the hold
  # was not on disk, and restarting the server opened the editor again
  # with the logged-out device's terminals still in it.
  test "a hold that cannot be written in one place outlives the server in the other", %{
    socket: socket,
    restart_file: restart
  } do
    {hold, copy} = hold_files()
    settings = [restart_file: restart, hold_file: hold, hold_copy: copy, restart_poll: 10]
    EditorUpstream.configure(socket, settings)

    File.mkdir_p!(hold |> Path.dirname() |> Path.dirname())

    for {broken, written} <- [{hold, copy}, {copy, hold}] do
      # Where its folder should be there is a file.
      File.rm_rf!(Path.dirname(broken))
      File.write!(Path.dirname(broken), "")

      log = capture_log(fn -> assert Guard.restart() == :asked end)
      assert log =~ "could not write a hold file"
      assert log =~ "the hold outlives the server"
      assert File.read!(written) == Guard.identity() <> "\n"

      File.rm!(restart)

      capture_log(fn ->
        Guard.forget()
        assert Guard.held?()

        # What the broken one says is not known, so the server asks for
        # the run that is there to be restarted.
        wait_until(fn -> File.exists?(restart) end)
        EditorUpstream.restart(socket)
        wait_until(fn -> not Guard.held?() end)
      end)

      refute File.exists?(written)
      File.rm!(Path.dirname(broken))
    end
  end

  test "a hold that could not be written at all is written once it can be", %{
    socket: socket,
    restart_file: restart
  } do
    {hold, copy} = hold_files()
    settings = [restart_file: restart, hold_file: hold, hold_copy: copy, restart_poll: 10]
    EditorUpstream.configure(socket, settings)
    root = hold |> Path.dirname() |> Path.dirname()
    File.write!(root, "")

    log =
      capture_log(fn ->
        assert Guard.restart() == :asked
        Process.sleep(60)
      end)

    # The logout is not refused for it, and it is said once for each.
    assert Guard.held?()
    assert log =~ "does not outlive the server"
    assert length(String.split(log, "could not write a hold file")) == 3

    File.rm!(root)
    held = Guard.identity() <> "\n"
    wait_until(fn -> File.read(hold) == {:ok, held} and File.read(copy) == {:ok, held} end)

    # And one that is lost while the hold lasts is written again.
    File.rm!(hold)
    wait_until(fn -> File.read(hold) == {:ok, held} end)
    Guard.forget()
    assert Guard.held?()
  end

  test "hold files that name different runs are a hold on the run that is there", %{
    socket: socket,
    restart_file: restart
  } do
    {hold, copy} = hold_files()
    settings = [restart_file: restart, hold_file: hold, hold_copy: copy, restart_poll: 10]
    EditorUpstream.configure(socket, settings)
    for file <- [hold, copy], do: File.mkdir_p!(Path.dirname(file))

    # One left from an earlier hold, which could not be written since.
    now = Guard.identity()
    File.write!(hold, now <> "\n")
    EditorUpstream.restart(socket)
    File.write!(copy, Guard.identity() <> "\n")
    refute Guard.identity() == now

    capture_log(fn ->
      Guard.forget()
      assert Guard.held?()
      wait_until(fn -> File.exists?(restart) end)
      Process.sleep(40)
      assert Guard.held?()

      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)

    refute File.exists?(hold) or File.exists?(copy)
  end

  test "with nothing named, the copy is beside the database", %{socket: socket} do
    copy = Joseph.Repo.config()[:database] <> "-editor-hold"
    refute File.exists?(copy)
    EditorUpstream.configure(socket, hold_copy: nil, restart_poll: 10)
    capture_log(fn -> assert Guard.restart() == :asked end)
    assert File.read!(copy) == Guard.identity() <> "\n"
    Guard.reset()
    refute File.exists?(copy)
  end

  test "a hold file that cannot be read is a hold", %{socket: socket, restart_file: restart} do
    {hold, copy} = hold_files()
    File.mkdir_p!(Path.dirname(hold))

    settings = [restart_file: restart, hold_file: hold, hold_copy: copy, restart_poll: 10]
    EditorUpstream.configure(socket, settings)

    # The guard's process is away, so it writes nothing while these are tried.
    :ok = Supervisor.terminate_child(Joseph.Supervisor, Guard)
    on_exit(fn -> Supervisor.restart_child(Joseph.Supervisor, Guard) end)

    for make <- [
          fn -> File.write!(hold, "") end,
          fn -> File.write!(hold, "not an identity") end,
          fn -> File.mkdir!(hold) end,
          fn -> File.ln_s!("/nowhere/at/all", hold) end
        ] do
      File.rm_rf!(hold)
      make.()
      Guard.forget()
      assert Guard.held?()
    end

    # Its run is not known, so the editor that is there is the one to end.
    File.rm_rf!(hold)
    File.write!(hold, "unknown\n")
    Guard.forget()
    {:ok, _pid} = Supervisor.restart_child(Joseph.Supervisor, Guard)

    capture_log(fn ->
      wait_until(fn -> File.read(hold) == {:ok, Guard.identity() <> "\n"} end)
      assert Guard.held?()
      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  # The guard's process was once asked to take the hold, and a caller
  # that found it away took the hold itself after the new process had
  # looked: nothing then watched for the restart, and the editor stayed
  # shut for good.
  test "a hold taken while the guard is away is let go once it is back", %{socket: socket} do
    :ok = Supervisor.terminate_child(Joseph.Supervisor, Guard)
    on_exit(fn -> Supervisor.restart_child(Joseph.Supervisor, Guard) end)

    capture_log(fn ->
      assert Guard.restart() == :asked
      assert Guard.held?()
      EditorUpstream.restart(socket)
      Process.sleep(40)
      assert Guard.held?()

      {:ok, _pid} = Supervisor.restart_child(Joseph.Supervisor, Guard)
      wait_until(fn -> not Guard.held?() end)
    end)
  end

  test "a second logout before the editor has restarted asks for nothing more", %{
    restart_file: file
  } do
    Guard.subscribe()
    capture_log(fn -> assert Guard.restart() == :asked end)
    assert_received {:editor, :restarting}
    File.rm!(file)

    assert Guard.restart() == :asked
    assert Guard.held?()
    refute_received {:editor, :restarting}
    refute File.exists?(file)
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

  defp device do
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    {:ok, device, _token} = Joseph.Auth.redeem_login_link(token, "Test browser")
    device
  end

  test "logging a device out restarts the editor" do
    device = device()

    refute Guard.held?()
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
    assert Guard.held?()

    # A device that was already logged out restarts nothing.
    Guard.reset()
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
    refute Guard.held?()
  end

  # The device was once revoked first and the editor restarted after, so
  # a server that stopped between the two left the device's terminals
  # running, and a second try found the device revoked and did nothing.
  test "the editor is shut before the device is revoked", %{restart_file: file} do
    device = device()

    # The revoke fails at the database, as it would for a server that
    # stopped there.
    Ecto.Adapters.SQL.query!(Joseph.Repo, "PRAGMA query_only = ON")

    capture_log(fn ->
      assert_raise Exqlite.Error, fn -> Joseph.Auth.revoke_device(device.id) end
    end)

    Ecto.Adapters.SQL.query!(Joseph.Repo, "PRAGMA query_only = OFF")

    assert Joseph.Auth.active_device?(device.id)
    assert Guard.held?()
    assert File.exists?(file)

    # The server starts again still shut, and the second try revokes.
    Guard.forget()
    assert Guard.held?()
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
    refute Joseph.Auth.active_device?(device.id)
    assert Guard.held?()
  end

  # A revoke that was at the database while the editor restarted: the
  # device was still logged in when the new editor opened, so that one is
  # ended too.
  test "an editor that restarted while the device was being revoked is restarted again", %{
    socket: socket
  } do
    device = device()
    test = self()

    # Runs in this process as the revoke's own query finishes: the editor
    # restarts there and is opened again, before the revoke goes on.
    :telemetry.attach(
      "guard-test-revoke",
      [:joseph, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if query =~ ~r/\AUPDATE "devices"/ and self() == test do
          assert Guard.held?()
          EditorUpstream.restart(socket)
          wait_until(fn -> not Guard.held?() end)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("guard-test-revoke") end)

    capture_log(fn ->
      Joseph.Auth.revoke_device(device.id)
      :telemetry.detach("guard-test-revoke")
      refute Joseph.Auth.active_device?(device.id)

      assert Guard.held?()
      Process.sleep(40)
      assert Guard.held?()

      EditorUpstream.restart(socket)
      wait_until(fn -> not Guard.held?() end)
    end)
  end
end
