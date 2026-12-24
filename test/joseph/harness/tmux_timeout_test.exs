defmodule Joseph.Harness.TmuxTimeoutTest do
  # A tmux that is slow, and one that has stopped answering. The module
  # changes the tmux command and socket for the whole application, so it
  # does not run beside other tests.
  use ExUnit.Case, async: false

  @moduletag :tmux
  @moduletag :tmp_dir

  alias Joseph.Harness.Tmux
  alias Joseph.Sessions.Session

  # Long enough for a tmux on a busy machine to answer, except in the
  # tests of one that does not.
  @patient 5_000

  setup %{tmp_dir: dir} do
    config = Application.get_env(:joseph, Tmux)
    socket = "#{config[:socket]}-t#{System.unique_integer([:positive])}"
    real = System.find_executable("tmux")
    wrapper = Path.join(dir, "tmux")

    # Runs tmux, and for a command that a file `slow-<command>` names once,
    # answers only after far longer than the limit: before tmux is asked
    # ("before") or once it has done it ("after").
    File.write!(wrapper, """
    #!/bin/sh
    slow="#{dir}/slow-$3"
    when=
    if [ -f "$slow" ]; then read -r when < "$slow"; rm "$slow"; fi
    [ "$when" = before ] && exec sleep 30
    "#{real}" "$@"
    status=$?
    [ "$when" = after ] && exec sleep 30
    exit $status
    """)

    File.chmod!(wrapper, 0o755)

    set = fn changes ->
      Application.put_env(:joseph, Tmux, Keyword.merge(config, [socket: socket] ++ changes))
    end

    set.(timeout: @patient, command: wrapper)

    on_exit(fn ->
      System.cmd(real, ["-L", socket, "kill-server"], stderr_to_stdout: true)
      %File.Stat{uid: uid} = File.stat!(dir)
      File.rm(Path.join([System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid}", socket]))
      Application.put_env(:joseph, Tmux, config)
    end)

    session = %Session{id: Ecto.UUID.generate()}
    heard = Path.join(dir, "heard")
    File.write!(heard, "")

    # An agent that writes down each line it is sent.
    script = ~s(while IFS= read -r line; do printf '%s\\n' "$line" >> '#{heard}'; done)
    :ok = Tmux.start(session, ["sh", "-c", script], dir)

    %{session: session, dir: dir, heard: heard, real: real, socket: socket, set: set}
  end

  defp slow(ctx, command, at), do: File.write!(Path.join(ctx.dir, "slow-" <> command), at)

  defp lines(ctx), do: ctx.heard |> File.read!() |> String.split("\n", trim: true)

  defp wait_for(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && wait_for(fun, tries - 1)
    end
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started}
  end

  # The process that serves the tests' own tmux socket.
  defp server_pid(ctx) do
    {pid, 0} = System.cmd(ctx.real, ["-L", ctx.socket, "display-message", "-p", "\#{pid}"])
    String.trim(pid)
  end

  test "a tmux server that has stopped does not hold up its caller", ctx do
    pid = server_pid(ctx)
    ctx.set.(timeout: 300)
    {_, 0} = System.cmd("sh", ["-c", "kill -STOP #{pid}"])

    try do
      # Under the five seconds that a caller of the session's process waits.
      assert {:unknown, ms} = timed(fn -> Tmux.status(ctx.session) end)
      assert ms < 4_000

      assert {{:error, :timeout}, ms} =
               timed(fn -> Tmux.submit(ctx.session, "hello", ctx.dir) end)

      assert ms < 4_000
      assert {:error, :timeout} = Tmux.capture(ctx.session)
      assert Tmux.last_output(ctx.session) == nil
      assert {:error, :timeout} = Tmux.kill(ctx.session)
    after
      {_, 0} = System.cmd("sh", ["-c", "kill -CONT #{pid}"])
    end
  end

  for {command, at} <- [
        {"load-buffer", "before"},
        {"load-buffer", "after"},
        {"paste-buffer", "before"},
        {"paste-buffer", "after"},
        {"send-keys", "before"},
        {"send-keys", "after"}
      ] do
    test "a message goes in once when #{command} hangs (#{at} it is done)", ctx do
      slow(ctx, unquote(command), unquote(at))
      ctx.set.(timeout: 1_000, command: Path.join(ctx.dir, "tmux"))
      assert {:error, :timeout} = Tmux.submit(ctx.session, "hello", ctx.dir)

      ctx.set.(timeout: @patient, command: Path.join(ctx.dir, "tmux"))
      assert :ok = Tmux.submit(ctx.session, "hello", ctx.dir)
      refute Tmux.unsent?("hello", ctx.dir)

      # The next message comes after it, and nothing in between.
      assert :ok = Tmux.submit(ctx.session, "again", ctx.dir)
      assert wait_for(fn -> "again" in lines(ctx) end)
      assert lines(ctx) == ["hello", "again"]
    end
  end

  test "the same text sent twice goes in twice", ctx do
    assert :ok = Tmux.submit(ctx.session, "hello", ctx.dir)
    assert :ok = Tmux.submit(ctx.session, "hello", ctx.dir)
    assert wait_for(fn -> length(lines(ctx)) == 2 end)
    assert lines(ctx) == ["hello", "hello"]
  end

  test "a start that ran out of time leaves nothing that could run later", ctx do
    session = %Session{id: Ecto.UUID.generate()}
    ran = Path.join(ctx.dir, "ran")
    argv = Tmux.launcher(ctx.dir, ["touch", ran], %{})

    slow(ctx, "new-session", "before")
    ctx.set.(start_timeout: 500, command: Path.join(ctx.dir, "tmux"))

    assert {:error, :timeout} = Tmux.start(session, argv, ctx.dir)
    refute File.exists?(List.last(argv))
    refute File.exists?(ran)
  end
end
