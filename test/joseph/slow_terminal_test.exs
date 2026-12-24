defmodule Joseph.SlowTerminalTest do
  @moduledoc """
  A session with a real tmux that is slow, or stopped, at the wrong moment:
  its agent is never ended for it, each message arrives once, and no key
  is pressed at a dialog. The agent is a stand-in with an input box like
  Claude Code's (`Joseph.StandInAgent`).
  """
  use Joseph.DataCase, async: false

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Harness.{ClaudeCode, Tmux}
  alias Joseph.{Sessions, SlowTmux, StandInAgent}
  alias Joseph.Sessions.Server

  @moduletag :tmux
  @moduletag :tmp_dir
  @moduletag :capture_log

  @patient 5_000

  setup %{tmp_dir: dir} do
    config = Application.get_env(:joseph, Tmux)
    harnesses = Application.get_env(:joseph, :harnesses)
    claude = Application.get_env(:joseph, ClaudeCode)
    socket = "#{config[:socket]}-s#{System.unique_integer([:positive])}"
    real = System.find_executable("tmux")
    wrapper = SlowTmux.write!(dir)

    set = fn changes ->
      base = [socket: socket, command: wrapper, timeout: @patient, blank_after: 300]
      Application.put_env(:joseph, Tmux, config |> Keyword.merge(base) |> Keyword.merge(changes))
    end

    set.([])
    Application.put_env(:joseph, :harnesses, %{"claude-code" => ClaudeCode})

    Application.put_env(:joseph, ClaudeCode,
      command: StandInAgent.write!(dir),
      config_file: Path.join(dir, "claude.json")
    )

    on_exit(fn ->
      stop_sessions()
      System.cmd(real, ["-L", socket, "kill-server"], stderr_to_stdout: true)
      %File.Stat{uid: uid} = File.stat!(dir)
      File.rm(Path.join([System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid}", socket]))
      Application.put_env(:joseph, Tmux, config)
      Application.put_env(:joseph, :harnesses, harnesses)

      if claude,
        do: Application.put_env(:joseph, ClaudeCode, claude),
        else: Application.delete_env(:joseph, ClaudeCode)
    end)

    # Another agent keeps the tmux server up, as on a real host.
    {_, 0} = System.cmd(real, ["-L", socket, "new-session", "-d", "-s", "other", "sleep 300"])

    parent = running_session(%{kind: "coordinator", name: "coordinator"})
    session = create_session(%{harness: "claude-code", parent_id: parent.id})
    %{dir: dir, real: real, socket: socket, set: set, parent: parent, session: session}
  end

  defp slow(ctx, command, at), do: SlowTmux.slow(ctx.dir, command, at)

  defp say(ctx, text), do: Sessions.send_input(ctx.session.id, %{body: text, sender: "user"})

  defp check(ctx) do
    pid = GenServer.whereis(Server.via(ctx.session.id))
    send(pid, :check_agent)
    :sys.get_state(pid, 60_000)
  end

  # Checks as the server does, until the input has the state.
  defp settled(ctx, text, state) do
    assert wait_for(fn ->
             check(ctx)
             input(ctx, text) == state
           end)
  end

  defp input(ctx, text) do
    Enum.find_value(Sessions.list_inputs(ctx.session.id), &(&1.body == text && &1.state))
  end

  defp status(ctx), do: Sessions.get_session(ctx.session.id).status
  defp types(ctx), do: for(event <- Sessions.list_events(ctx.session.id), do: event.type)
  defp heard(ctx), do: StandInAgent.heard(ctx.dir)
  defp heard?(ctx, messages), do: wait_for(fn -> heard(ctx) == messages end)

  defp wait_for(fun, tries \\ 150) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(40) && wait_for(fun, tries - 1)
    end
  end

  defp server_pid(ctx) do
    {pid, 0} = System.cmd(ctx.real, ["-L", ctx.socket, "display-message", "-p", "\#{pid}"])
    String.trim(pid)
  end

  # A session whose agent has had its brief and waits for a message.
  defp idle(ctx) do
    {:ok, _} = say(ctx, "the brief")
    {:ok, _} = Sessions.start(ctx.session.id)
    assert heard?(ctx, ["the brief"])
    assert wait_for(fn -> Tmux.capture(ctx.session) |> elem(1) =~ "? for shortcuts" end)
    :ok = Sessions.signal(ctx.session.id, "turn_ended")
    assert status(ctx) == "idle"
  end

  # The server stops while `fun` is on its way through the session's
  # process, once `now?` holds, and starts again.
  defp stop_during(ctx, now?, fun) do
    pid = GenServer.whereis(Server.via(ctx.session.id))
    ref = Process.monitor(pid)
    caller = spawn(fn -> catch_exit(fun.()) end)
    assert wait_for(now?)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Process.exit(caller, :kill)

    assert wait_for(fn ->
             GenServer.whereis(Server.via(ctx.session.id)) not in [nil, pid]
           end)

    ctx.set.([])
    :sys.get_state(GenServer.whereis(Server.via(ctx.session.id)), 60_000)
  end

  defp one_healthy_agent(ctx) do
    assert Tmux.status(ctx.session) == :running
    assert StandInAgent.starts(ctx.dir) == 1
    refute "harness_error" in types(ctx)
    assert Enum.count(types(ctx), &(&1 == "harness_started")) == 1
    assert Sessions.list_inputs(ctx.parent.id) == []
  end

  describe "a start that tmux does not answer in time" do
    test "is taken over when the agent runs, with its brief given once", ctx do
      {:ok, _} = say(ctx, "the brief")
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 1_500)

      {:ok, _} = Sessions.start(ctx.session.id)
      assert status(ctx) == "running"
      check(ctx)
      check(ctx)

      assert heard?(ctx, ["the brief"])
      one_healthy_agent(ctx)
      assert input(ctx, "the brief") == "delivered"
    end

    test "gives one agent when tmux was stopped and goes on during the next try", ctx do
      {:ok, _} = say(ctx, "the brief")
      pid = server_pid(ctx)
      ctx.set.(start_timeout: 800, timeout: 500)
      {_, 0} = System.cmd("kill", ["-STOP", pid])

      try do
        {:ok, _} = Sessions.start(ctx.session.id)
        assert status(ctx) == "starting"
        assert input(ctx, "the brief") == "queued"
        spawn(fn -> Process.sleep(400) && System.cmd("kill", ["-CONT", pid]) end)
        ctx.set.([])
        check(ctx)
      after
        System.cmd("kill", ["-CONT", pid])
      end

      settled(ctx, "the brief", "delivered")
      assert heard?(ctx, ["the brief"])
      one_healthy_agent(ctx)
    end

    test "is taken over by a server that stopped at that moment", ctx do
      {:ok, _} = say(ctx, "the brief")
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 20_000)

      stop_during(ctx, fn -> heard(ctx) != [] end, fn -> Sessions.start(ctx.session.id) end)

      assert status(ctx) == "running"
      assert input(ctx, "the brief") == "delivered"
      check(ctx)
      assert heard(ctx) == ["the brief"]
      one_healthy_agent(ctx)

      # It is the agent's own conversation that is resumed later.
      native = Sessions.get_session(ctx.session.id).native_session_id
      assert {:ran, %{native_session_id: ^native}} = Tmux.last_launch(ctx.session)
    end

    test "is made again by a server that stopped before tmux did it", ctx do
      {:ok, _} = say(ctx, "the brief")
      slow(ctx, "new-session", "before")
      ctx.set.(start_timeout: 20_000)
      asked? = fn -> SlowTmux.asked?(ctx.dir, "new-session") end

      stop_during(ctx, asked?, fn -> Sessions.start(ctx.session.id) end)

      settled(ctx, "the brief", "delivered")
      assert heard?(ctx, ["the brief"])
      one_healthy_agent(ctx)
    end
  end

  describe "a message that brings an agent back" do
    setup ctx do
      idle(ctx)
      :ok = Tmux.kill(ctx.session)
      %{ctx: ctx}
    end

    test "arrives once when tmux does not answer in time", ctx do
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 1_500)
      {:ok, _} = say(ctx, "deploy it")
      check(ctx)
      check(ctx)

      assert heard?(ctx, ["the brief", "deploy it"])
      assert input(ctx, "deploy it") == "delivered"
      assert StandInAgent.starts(ctx.dir) == 2
      assert Tmux.status(ctx.session) == :running
    end

    test "arrives once when the server stops at that moment", ctx do
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 20_000)

      stop_during(ctx, fn -> length(heard(ctx)) == 2 end, fn -> say(ctx, "deploy it") end)

      settled(ctx, "deploy it", "delivered")
      check(ctx)
      assert heard(ctx) == ["the brief", "deploy it"]
      assert StandInAgent.starts(ctx.dir) == 2
    end
  end

  describe "a message whose Enter got no answer" do
    setup ctx do
      idle(ctx)
      slow(ctx, "send-keys", "after")
      ctx.set.(timeout: 1_000)
      {:ok, input} = say(ctx, "write x")
      assert heard?(ctx, ["the brief", "write x"])
      ctx.set.([])
      %{input: input}
    end

    test "is delivered, and no turn is waited for that will not come", ctx do
      settled(ctx, "write x", "delivered")
      assert status(ctx) == "idle"
      assert heard(ctx) == ["the brief", "write x"]

      {:ok, _} = say(ctx, "and y")
      assert heard?(ctx, ["the brief", "write x", "and y"])
      assert status(ctx) == "running"
    end

    test "approves nothing in the dialog that its turn opened", ctx do
      File.write!(Path.join(ctx.dir, "dialog"), "")
      assert wait_for(fn -> Tmux.capture(ctx.session) |> elem(1) =~ "Do you want to" end)

      check(ctx)
      check(ctx)
      assert heard(ctx) == ["the brief", "write x"]
      assert input(ctx, "write x") == "queued"

      File.rm!(Path.join(ctx.dir, "dialog"))
      settled(ctx, "write x", "delivered")
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "cannot be cancelled", ctx do
      assert Sessions.cancel_input(ctx.session.id, ctx.input.seq, %{}) ==
               {:error, :already_delivered}
    end
  end

  describe "a message whose paste got no answer" do
    setup ctx do
      idle(ctx)
      slow(ctx, "paste-buffer", "after")
      ctx.set.(timeout: 1_000)
      {:ok, input} = say(ctx, "delete the branch.")
      assert wait_for(fn -> StandInAgent.box(ctx.dir) == "delete the branch." end)
      ctx.set.([])
      %{input: input}
    end

    test "does not reach the agent once it is cancelled", ctx do
      assert {:ok, %{state: "cancelled"}} =
               Sessions.cancel_input(ctx.session.id, ctx.input.seq, %{})

      {:ok, _} = say(ctx, "how are you?")
      settled(ctx, "how are you?", "delivered")
      assert heard?(ctx, ["the brief", "how are you?"])
    end

    test "does not either when it was cancelled while a dialog hid the box", ctx do
      File.write!(Path.join(ctx.dir, "dialog"), "")
      assert wait_for(fn -> Tmux.capture(ctx.session) |> elem(1) =~ "Do you want to" end)

      assert {:ok, %{state: "cancelled"}} =
               Sessions.cancel_input(ctx.session.id, ctx.input.seq, %{})

      {:ok, _} = say(ctx, "how are you?")
      assert input(ctx, "how are you?") == "queued"

      File.rm!(Path.join(ctx.dir, "dialog"))
      settled(ctx, "how are you?", "delivered")
      assert heard?(ctx, ["the brief", "how are you?"])
    end
  end

  test "a message goes in as it always did when tmux answers", ctx do
    log =
      capture_log(fn ->
        idle(ctx)
        {:ok, _} = say(ctx, "one")
        assert heard?(ctx, ["the brief", "one"])
        :ok = Sessions.signal(ctx.session.id, "turn_ended")
        {:ok, _} = say(ctx, "two")
        assert heard?(ctx, ["the brief", "one", "two"])
      end)

    refute log =~ "did not answer in time"
    refute "input_held" in types(ctx)
    one_healthy_agent(ctx)
  end
end
