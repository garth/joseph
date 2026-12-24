defmodule Joseph.Harness.TmuxTimeoutTest do
  # A tmux that is slow, and one that has stopped answering. The module
  # changes the tmux command and socket for the whole application, so it
  # does not run beside other tests.
  use ExUnit.Case, async: false

  @moduletag :tmux
  @moduletag :tmp_dir

  alias Joseph.Harness.ClaudeCode.Screen
  alias Joseph.Harness.Tmux
  alias Joseph.Sessions.Session
  alias Joseph.{SlowTmux, StandInAgent}

  # Long enough for a tmux on a busy machine to answer, except in the
  # tests of one that does not.
  @patient 5_000

  setup %{tmp_dir: dir} do
    config = Application.get_env(:joseph, Tmux)
    socket = "#{config[:socket]}-t#{System.unique_integer([:positive])}"
    real = System.find_executable("tmux")
    wrapper = SlowTmux.write!(dir)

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
    :ok = Tmux.start(session, ["bash", StandInAgent.write!(dir)], dir)
    ctx = %{session: session, dir: dir, real: real, socket: socket, set: set, wrapper: wrapper}
    assert wait_for(fn -> box(ctx) == :empty end)
    ctx
  end

  defp slow(ctx, command, at), do: SlowTmux.slow(ctx.dir, command, at)

  defp lines(ctx), do: StandInAgent.heard(ctx.dir)

  defp box(ctx) do
    {:ok, screen} = Tmux.capture(ctx.session, escapes: true)
    Screen.box(screen)
  end

  defp submit(ctx, text), do: Tmux.submit(ctx.session, text, ctx.dir, &Screen.box/1)
  defp retract(ctx, text), do: Tmux.retract(ctx.session, text, ctx.dir, &Screen.box/1)

  # As the session server does, which tries again at each of its checks.
  defp until_settled(fun, tries \\ 60) do
    case fun.() do
      not_known when not_known in [{:error, :timeout}, :unsure] and tries > 0 ->
        Process.sleep(50)
        until_settled(fun, tries - 1)

      result ->
        result
    end
  end

  # A try to send `text` that ran out of time at `command`.
  defp interrupted(ctx, text, command, at) do
    slow(ctx, command, at)
    ctx.set.(timeout: 1_000, command: ctx.wrapper)
    assert {:error, :timeout} = submit(ctx, text)
    ctx.set.(timeout: @patient, command: ctx.wrapper, blank_after: 500)
    assert wait_for(fn -> at == "before" or command == "load-buffer" or drawn?(ctx, text) end)
  end

  defp drawn?(ctx, text), do: StandInAgent.box(ctx.dir) == text or text in lines(ctx)

  defp dialog(ctx, shown?) do
    file = Path.join(ctx.dir, "dialog")
    if shown?, do: File.write!(file, ""), else: File.rm!(file)
    assert wait_for(fn -> box(ctx) == :dialog == shown? end)
  end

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
      interrupted(ctx, "hello", unquote(command), unquote(at))
      # Whether the Enter was done says whether a turn is still to begin.
      sent? = {unquote(command), unquote(at)} == {"send-keys", "after"}

      assert until_settled(fn -> submit(ctx, "hello") end) == if(sent?, do: :already, else: :ok)
      refute Tmux.unsent?(ctx.dir)

      # The next message comes after it, and nothing in between.
      assert :ok = submit(ctx, "again")
      assert wait_for(fn -> "again" in lines(ctx) end)
      assert lines(ctx) == ["hello", "again"]
    end
  end

  test "a message of many lines is known by how the box draws it", ctx do
    text = Enum.map_join(1..12, "\n", &"line #{&1}")
    File.write!(Path.join(ctx.dir, "fold"), "[Pasted text #3 +11 lines]")
    interrupted(ctx, text, "send-keys", "before")
    assert :ok = submit(ctx, text)
    assert wait_for(fn -> lines(ctx) == [String.replace(text, "\n", "|")] end)
  end

  test "a paste of another length is somebody else's", ctx do
    File.write!(Path.join(ctx.dir, "fold"), "[Pasted text #3 +12 lines]")
    text = Enum.map_join(1..12, "\n", &"line #{&1}")
    interrupted(ctx, text, "send-keys", "before")
    assert {:hold, :draft} = submit(ctx, text)
    assert lines(ctx) == []
  end

  describe "a second try presses no Enter" do
    for {command, at} <- [
          {"paste-buffer", "after"},
          {"send-keys", "before"},
          {"send-keys", "after"}
        ] do
      test "at a dialog that opened after #{command} hung (#{at} it was done)", ctx do
        interrupted(ctx, "hello", unquote(command), unquote(at))
        dialog(ctx, true)

        assert {:hold, :dialog} = submit(ctx, "hello")
        assert {:hold, :dialog} = submit(ctx, "hello")
        refute "APPROVED" in lines(ctx)

        dialog(ctx, false)
        until_settled(fn -> submit(ctx, "hello") end)
        assert wait_for(fn -> lines(ctx) == ["hello"] end)
      end
    end

    test "at a dialog that was there when the paste went", ctx do
      dialog(ctx, true)
      slow(ctx, "paste-buffer", "after")
      ctx.set.(timeout: 1_000, command: ctx.wrapper)
      assert {:error, :timeout} = submit(ctx, "hello")

      ctx.set.(timeout: @patient, command: ctx.wrapper, blank_after: 500)
      assert {:hold, :dialog} = submit(ctx, "hello")
      dialog(ctx, false)

      # The dialog took no text, so it is typed again.
      assert :ok = until_settled(fn -> submit(ctx, "hello") end)
      assert wait_for(fn -> lines(ctx) == ["hello"] end)
    end

    test "for what a person typed after it", ctx do
      interrupted(ctx, "hello", "send-keys", "after")
      {_, 0} = System.cmd(ctx.real, ["-L", ctx.socket, "send-keys", "-l", "a draft"])
      assert wait_for(fn -> StandInAgent.box(ctx.dir) == "a draft" end)

      assert {:hold, :draft} = submit(ctx, "hello")
      assert StandInAgent.box(ctx.dir) == "a draft"
      assert lines(ctx) == ["hello"]
    end

    test "at a screen it cannot read", ctx do
      interrupted(ctx, "hello", "send-keys", "before")
      assert {:hold, :unreadable} = Tmux.submit(ctx.session, "hello", ctx.dir)
      assert {:hold, :unreadable} = Tmux.submit(ctx.session, "hello", ctx.dir, fn _ -> nil end)
      assert lines(ctx) == []
    end

    test "while the agent is held up and has not drawn the text", ctx do
      frozen = Path.join(ctx.dir, "frozen")
      File.write!(frozen, "")
      Process.sleep(100)
      slow(ctx, "paste-buffer", "after")
      ctx.set.(timeout: 1_000, command: ctx.wrapper)

      assert {:error, :timeout} = submit(ctx, "hello")
      ctx.set.(timeout: @patient, command: ctx.wrapper)
      assert {:error, :timeout} = submit(ctx, "hello")
      File.rm!(frozen)

      assert :ok = until_settled(fn -> submit(ctx, "hello") end)
      assert wait_for(fn -> lines(ctx) == ["hello"] end)
    end
  end

  describe "a message that ran out of time and was given up" do
    test "is taken out of the box before the next one goes in", ctx do
      interrupted(ctx, "delete\neverything", "send-keys", "before")
      assert :ok = submit(ctx, "hello")
      assert wait_for(fn -> lines(ctx) == ["hello"] end)
    end

    test "is not typed later when tmux still held it", ctx do
      interrupted(ctx, "delete", "paste-buffer", "before")
      assert retract(ctx, "delete") == :removed
      assert {:error, {:tmux, "no buffer" <> _}} = show_buffer(ctx)
      assert :ok = submit(ctx, "hello")
      assert wait_for(fn -> lines(ctx) == ["hello"] end)
    end

    test "stays in the box, with nothing added, while a dialog hides it", ctx do
      interrupted(ctx, "delete", "send-keys", "before")
      dialog(ctx, true)
      assert retract(ctx, "delete") == :unsure
      assert {:hold, :dialog} = submit(ctx, "hello")
      dialog(ctx, false)
      assert :ok = submit(ctx, "hello")
      assert wait_for(fn -> lines(ctx) == ["hello"] end)
    end

    test "is known to be sent when its Enter was done", ctx do
      interrupted(ctx, "delete", "send-keys", "after")
      assert retract(ctx, "something else") == :none
      assert until_settled(fn -> retract(ctx, "delete") end) == :sent
      assert retract(ctx, "delete") == :none
    end
  end

  defp show_buffer(ctx) do
    case System.cmd(
           ctx.real,
           ["-L", ctx.socket, "show-buffer", "-b", "joseph-" <> ctx.session.id],
           stderr_to_stdout: true
         ) do
      {text, 0} -> {:ok, text}
      {text, _} -> {:error, {:tmux, text}}
    end
  end

  test "the same text sent twice goes in twice", ctx do
    assert :ok = submit(ctx, "hello")
    assert :ok = submit(ctx, "hello")
    assert wait_for(fn -> length(lines(ctx)) == 2 end)
    assert lines(ctx) == ["hello", "hello"]
  end

  describe "a start that ran out of time" do
    setup ctx do
      session = %Session{id: Ecto.UUID.generate()}
      runtime = Path.join(Joseph.Paths.get(:runtime), session.id)
      File.mkdir_p!(runtime)
      on_exit(fn -> File.rm_rf(runtime) end)
      ran = Path.join(ctx.dir, "ran")
      script = ~s(echo ran >> '#{ran}'; exec sleep 60)
      note = %{native_session_id: "native", input_seq: 3}

      %{
        starting: session,
        runtime: runtime,
        ran: ran,
        write: fn -> Tmux.launcher(runtime, ["sh", "-c", script], %{}, note) end
      }
    end

    defp ran(ctx) do
      case File.read(ctx.ran) do
        {:ok, text} -> length(String.split(text, "\n", trim: true))
        _ -> 0
      end
    end

    test "leaves nothing that could run later", ctx do
      argv = ctx.write.()
      slow(ctx, "new-session", "before")
      ctx.set.(start_timeout: 500, command: ctx.wrapper)

      assert {:error, :timeout} = Tmux.start(ctx.starting, argv, ctx.dir)
      refute File.exists?(List.last(argv))
      assert Tmux.last_launch(ctx.starting) == :none
      assert Tmux.status(ctx.starting) == :exited
      assert ran(ctx) == 0
    end

    test "is a start when the agent runs all the same", ctx do
      argv = ctx.write.()
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 1_000, timeout: @patient, command: ctx.wrapper)

      assert :ok = Tmux.start(ctx.starting, argv, ctx.dir)
      assert Tmux.status(ctx.starting) == :running
      assert wait_for(fn -> ran(ctx) == 1 end)

      assert Tmux.last_launch(ctx.starting) ==
               {:ran, %{native_session_id: "native", input_seq: 3}}
    end

    test "gives one agent when a stopped tmux does it later", ctx do
      pid = server_pid(ctx)
      argv = ctx.write.()
      ctx.set.(start_timeout: 500, timeout: 500)
      {_, 0} = System.cmd("kill", ["-STOP", pid])

      try do
        assert {:error, :timeout} = Tmux.start(ctx.starting, argv, ctx.dir)
      after
        {_, 0} = System.cmd("kill", ["-CONT", pid])
      end

      # The next try may still meet the shell of the first, and never
      # takes it for an agent or ends it.
      ctx.set.(timeout: @patient)

      assert :ok = until_settled(fn -> Tmux.start(ctx.starting, ctx.write.(), ctx.dir) end)
      assert wait_for(fn -> ran(ctx) == 1 end)
      Process.sleep(300)
      assert ran(ctx) == 1
      assert Tmux.status(ctx.starting) == :running
    end

    test "does not end a session of that name that is there", ctx do
      assert :ok = Tmux.start(ctx.starting, ctx.write.(), ctx.dir)
      assert {:error, :timeout} = Tmux.start(ctx.starting, ctx.write.(), ctx.dir)
      assert Tmux.presence(ctx.starting) == :alive
      assert wait_for(fn -> ran(ctx) == 1 end)
    end
  end
end
