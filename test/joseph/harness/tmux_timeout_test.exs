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
    assert wait_for(fn -> StandInAgent.starts(dir) == 1 and state(ctx) == :prompt end)
    ctx
  end

  defp slow(ctx, command, at), do: SlowTmux.slow(ctx.dir, command, at)

  defp lines(ctx), do: StandInAgent.heard(ctx.dir)

  defp state(ctx) do
    {:ok, screen} = Tmux.capture(ctx.session, escapes: true)
    read(screen)
  end

  defp read(screen), do: screen |> Screen.without_suggestion() |> Screen.state()

  # As a message that is sent again goes in, which reads the screen first.
  defp submit(ctx, text), do: Tmux.submit(ctx.session, text, ctx.dir, state: &read/1)

  # As the session server does, which tries again at each of its checks.
  defp until_settled(fun, tries \\ 60) do
    case fun.() do
      {:error, :timeout} when tries > 0 ->
        Process.sleep(50)
        until_settled(fun, tries - 1)

      result ->
        result
    end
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

  test "a tmux server that is up says since when, and one that was killed is gone", ctx do
    assert {:ok, since} = Tmux.server_since()
    assert DateTime.diff(DateTime.utc_now(), since) in 0..60

    {_, 0} = System.cmd(ctx.real, ["-L", ctx.socket, "kill-server"])
    assert wait_for(fn -> Tmux.server_since() == :none end)
    assert Tmux.status(ctx.session) == :exited

    # Another session's agent starts a new one.
    dir = Path.join(ctx.dir, "other")
    File.mkdir_p!(dir)
    :ok = Tmux.start(%Session{id: Ecto.UUID.generate()}, ["sleep", "60"], dir)
    assert {:ok, again} = Tmux.server_since()
    refute DateTime.before?(again, since)
    assert Tmux.status(ctx.session) == :exited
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
               timed(fn -> submit(ctx, "hello") end)

      assert ms < 4_000
      assert {:error, :timeout} = Tmux.capture(ctx.session)
      assert Tmux.last_output(ctx.session) == nil
      assert {:error, :timeout} = Tmux.kill(ctx.session)
    after
      {_, 0} = System.cmd("sh", ["-c", "kill -CONT #{pid}"])
    end
  end

  for {command, at, answer} <- [
        {"capture-pane", "before", {:error, :timeout}},
        {"load-buffer", "after", {:error, :timeout}},
        {"paste-buffer", "before", :unsure},
        {"paste-buffer", "after", :unsure},
        {"send-keys", "before", :unsure},
        {"send-keys", "after", :unsure}
      ] do
    test "a message is #{inspect(answer)} when #{command} hangs (#{at} it is done)", ctx do
      slow(ctx, unquote(command), unquote(at))
      ctx.set.(timeout: 1_000, command: ctx.wrapper)
      assert submit(ctx, "hello") == unquote(Macro.escape(answer))
    end
  end

  describe "the text of a message that was not pasted" do
    defp buffers(ctx) do
      {names, 0} =
        System.cmd(ctx.real, ["-L", ctx.socket, "list-buffers", "-F", "\#{buffer_name}"])

      String.split(names, "\n", trim: true)
    end

    test "is not left in tmux when the paste fails", ctx do
      # The pane goes once the text is loaded.
      gone = fn ->
        assert [_] = buffers(ctx)
        other = ["new-session", "-d", "-s", "other", "sleep 60"]
        {_, 0} = System.cmd(ctx.real, ["-L", ctx.socket | other])
        :ok = Tmux.kill(ctx.session)
      end

      assert {:error, {:tmux, _}} = Tmux.submit(ctx.session, "hello", ctx.dir, typing: gone)
      assert wait_for(fn -> buffers(ctx) == [] end)
    end

    for {command, at} <- [{"load-buffer", "after"}, {"paste-buffer", "before"}] do
      test "is not left in tmux when #{command} hangs (#{at} it is done)", ctx do
        slow(ctx, unquote(command), unquote(at))
        ctx.set.(timeout: 1_000, command: ctx.wrapper)
        refute submit(ctx, "hello") == :ok
        assert wait_for(fn -> buffers(ctx) == [] end)
      end
    end

    test "is taken out at the second try when the first fails", ctx do
      slow(ctx, "paste-buffer", "before")
      slow(ctx, "delete-buffer", "before")

      ctx.set.(
        timeout: 1_000,
        delete_buffer_timeout: 500,
        delete_buffer_retry: 100,
        command: ctx.wrapper
      )

      refute submit(ctx, "hello") == :ok
      assert wait_for(fn -> buffers(ctx) == [] end)
      assert SlowTmux.asked?(ctx.dir, "delete-buffer")
    end

    test "has a name that no other paste has had, before a restart either", ctx do
      seen = fn -> send(self(), {:buffers, buffers(ctx)}) end
      assert :ok = Tmux.submit(ctx.session, "hello", ctx.dir, typing: seen)
      assert_received {:buffers, [buffer]}
      name = Tmux.name(ctx.session) <> "-"
      assert String.starts_with?(buffer, name)
      assert {:ok, _} = buffer |> String.replace_prefix(name, "") |> Ecto.UUID.cast()
    end
  end

  test "a message is held when there is text in the box, or a dialog", ctx do
    slow(ctx, "send-keys", "before")
    ctx.set.(timeout: 1_000, command: ctx.wrapper)
    assert submit(ctx, "hello") == :unsure
    ctx.set.(timeout: @patient, command: ctx.wrapper)
    assert wait_for(fn -> StandInAgent.shows?(ctx.session, "hello") end)
    assert submit(ctx, "again") == {:hold, :draft}
    assert StandInAgent.box(ctx.dir) == "hello"
    assert lines(ctx) == []
  end

  test "a message goes in with the screen not read, unless that is asked for", ctx do
    typing = fn -> send(self(), {:typing, StandInAgent.box(ctx.dir)}) end
    slow(ctx, "capture-pane", "before")
    assert :ok = Tmux.submit(ctx.session, "hello", ctx.dir, typing: typing)
    assert_received {:typing, ""}
    assert wait_for(fn -> lines(ctx) == ["hello"] end)

    ctx.set.(timeout: 1_000, command: ctx.wrapper)
    opts = [state: &read/1, typing: typing]
    assert {:error, :timeout} = Tmux.submit(ctx.session, "again", ctx.dir, opts)
    refute_received {:typing, _box}
  end

  test "the same text sent twice goes in twice", ctx do
    assert :ok = submit(ctx, "hello")
    # The box shows the first one until the agent has taken it.
    assert wait_for(fn -> lines(ctx) == ["hello"] and state(ctx) == :prompt end)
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

    test "is not known to have failed while nothing says who took it", ctx do
      assert :ok = Tmux.start(ctx.starting, ctx.write.(), ctx.dir)
      ctx.runtime |> Path.join("launch-*") |> Path.wildcard() |> Enum.each(&File.rm!/1)

      assert Tmux.last_launch(ctx.starting) ==
               {:ran, %{native_session_id: nil, input_seq: nil}}

      slow(ctx, "has-session", "before")
      slow(ctx, "list-panes", "before")
      ctx.set.(timeout: 300, command: ctx.wrapper)
      assert {:error, _} = Tmux.last_launch(ctx.starting)
    end

    # The options and the brief of a sandboxed launch. The sandbox is never
    # made here, since these are about who ends up with the files.
    defp sandboxed(ctx) do
      sandbox = %Joseph.Sandbox{command: "/invented/bwrap", home: ctx.dir, args: []}
      note = %{native_session_id: "native", input_seq: 3, sandbox: sandbox}
      argv = Tmux.launcher(ctx.runtime, ["agent", "the brief"], %{"TOKEN" => "invented"}, note)
      assert left(ctx) == ~w(launch.sh sandbox.agent sandbox.args)
      {%{ctx.starting | sandbox: true}, argv}
    end

    defp left(ctx) do
      for name <- ~w(launch.sh sandbox.agent sandbox.args),
          File.exists?(Path.join(ctx.runtime, name)),
          do: name
    end

    test "leaves neither the token nor the brief of a sandboxed one", ctx do
      {session, argv} = sandboxed(ctx)
      slow(ctx, "new-session", "before")
      ctx.set.(start_timeout: 500, command: ctx.wrapper)
      assert {:error, :timeout} = Tmux.start(session, argv, ctx.dir)
      assert left(ctx) == []
    end

    test "leaves neither when the claim is gone, or tmux refused", ctx do
      {session, argv} = sandboxed(ctx)
      ctx.runtime |> Path.join("launch-*") |> Path.wildcard() |> Enum.each(&File.rm!/1)
      slow(ctx, "new-session", "before")
      ctx.set.(start_timeout: 500, command: ctx.wrapper)
      assert {:error, :launcher_left} = Tmux.start(session, argv, ctx.dir)
      assert left(ctx) == []

      {session, argv} = sandboxed(ctx)
      ctx.set.(command: "false")
      assert {:error, {:tmux, _}} = Tmux.start(session, argv, ctx.dir)
      assert left(ctx) == []
    end

    @tag :capture_log
    test "leaves the files to a sandboxed one that runs after all", ctx do
      {session, argv} = sandboxed(ctx)
      claim = fn state -> ctx.runtime |> Path.join("launch-*." <> state) |> Path.wildcard() end

      # A tmux that starts the launcher and then says that it failed. The
      # launcher has its claim and has read nothing yet: here it does so once
      # it is looked for, and says what it still found.
      tmux = Path.join(ctx.dir, "tmux-that-fails")
      [waiting] = claim.("waiting")

      File.write!(tmux, """
      #!/bin/sh
      case "$*" in
        *new-session*)
          mv '#{waiting}' '#{String.replace_suffix(waiting, ".waiting", ".ran")}'
          echo "an invented failure" >&2
          exit 1 ;;
        *has-session*|*list-panes*)
          ls '#{ctx.runtime}' >> '#{ctx.ran}' ;;
      esac
      exit 1
      """)

      File.chmod!(tmux, 0o755)
      ctx.set.(command: tmux, launch_wait: 300)
      assert {:error, _} = Tmux.start(session, argv, ctx.dir)

      # They were there while it could still read them, and are gone once the
      # start had come to nothing.
      assert File.read!(ctx.ran) =~ "sandbox.args"
      assert left(ctx) == []
    end

    test "does not end a session of that name that is there", ctx do
      assert :ok = Tmux.start(ctx.starting, ctx.write.(), ctx.dir)
      assert {:error, :timeout} = Tmux.start(ctx.starting, ctx.write.(), ctx.dir)
      assert Tmux.presence(ctx.starting) == :alive
      assert wait_for(fn -> ran(ctx) == 1 end)
    end
  end
end
