defmodule Joseph.SlowTerminalTest do
  @moduledoc """
  A session with a real tmux that is slow, or stopped, at the wrong moment:
  its agent is never ended for it, and a message that got no answer waits
  for the user to choose, with nothing typed or erased. The agent is a
  stand-in with an input box like Claude Code's (`Joseph.StandInAgent`).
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

  # A call to the session waits behind a tmux that hangs for `@patient`, so
  # it has to outlast that. On a real server a call waits 5 s and tmux 2 s.
  @call_timeout 30_000

  setup %{tmp_dir: dir} do
    config = Application.get_env(:joseph, Tmux)
    harnesses = Application.get_env(:joseph, :harnesses)
    claude = Application.get_env(:joseph, ClaudeCode)
    calls = Application.get_env(:joseph, Sessions)
    socket = "#{config[:socket]}-s#{System.unique_integer([:positive])}"
    real = System.find_executable("tmux")
    wrapper = SlowTmux.write!(dir)

    set = fn changes ->
      base = [socket: socket, command: wrapper, timeout: @patient]
      Application.put_env(:joseph, Tmux, config |> Keyword.merge(base) |> Keyword.merge(changes))
    end

    set.([])
    Application.put_env(:joseph, :unconfirmed_grace, 0)
    Application.put_env(:joseph, :harnesses, %{"claude-code" => ClaudeCode})

    Application.put_env(:joseph, ClaudeCode,
      command: StandInAgent.write!(dir),
      config_file: Path.join(dir, "claude.json"),
      # The end of a turn looks for its transcript in every folder there, and
      # the home directory of whoever runs the tests can have hundreds.
      projects_dir: Path.join(dir, "projects")
    )

    Application.put_env(:joseph, Sessions, call_timeout: @call_timeout)

    on_exit(fn ->
      stop_sessions()
      Application.delete_env(:joseph, :unconfirmed_grace)
      Application.put_env(:joseph, :waiting_after, nil)
      System.cmd(real, ["-L", socket, "kill-server"], stderr_to_stdout: true)
      %File.Stat{uid: uid} = File.stat!(dir)
      File.rm(Path.join([System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid}", socket]))
      Application.put_env(:joseph, Tmux, config)
      Application.put_env(:joseph, :harnesses, harnesses)

      if claude,
        do: Application.put_env(:joseph, ClaudeCode, claude),
        else: Application.delete_env(:joseph, ClaudeCode)

      if calls,
        do: Application.put_env(:joseph, Sessions, calls),
        else: Application.delete_env(:joseph, Sessions)
    end)

    # Another agent keeps the tmux server up, as on a real host.
    {_, 0} = System.cmd(real, ["-L", socket, "new-session", "-d", "-s", "other", "sleep 300"])

    parent = running_session(%{kind: "coordinator", name: "coordinator"})
    session = create_session(%{harness: "claude-code", parent_id: parent.id})
    %{dir: dir, real: real, socket: socket, set: set, parent: parent, session: session}
  end

  defp waiting(ctx), do: ctx.session.id |> Sessions.get_session() |> Sessions.waiting_message()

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

  # Waits for the screen, which is what the server reads.
  defp shows?(ctx, text), do: wait_for(fn -> StandInAgent.shows?(ctx.session, text) end)

  defp wait_for(fun, tries \\ 500) do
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

  defp attention(ctx), do: Sessions.get_session(ctx.session.id).attention

  # What Joseph has been told, by type.
  defp told(ctx) do
    for input <- Sessions.list_inputs(ctx.parent.id),
        [_, type] = Regex.run(~r/"type":\s*"(\w+)"/, input.body) || [nil, input.body],
        do: type
  end

  # What a person types into the task's terminal.
  defp type(ctx, keys) do
    target = "=" <> Tmux.name(ctx.session) <> ":"
    {_, 0} = System.cmd(ctx.real, ["-L", ctx.socket, "send-keys", "-t", target | keys])
  end

  # A message whose `command` tmux gave no answer to, once that is told.
  # The limit holds for the commands before it too, and on a busy machine
  # one of those can take a second.
  defp unanswered(ctx, text, command, at) do
    slow(ctx, command, at)
    ctx.set.(timeout: 2_500)
    {:ok, input} = say(ctx, text)
    ctx.set.([])
    check(ctx)
    assert {%{state: "unconfirmed"}, hold} = Sessions.unconfirmed_input(ctx.session.id)
    {input, hold}
  end

  defp restart(ctx) do
    pid = GenServer.whereis(Server.via(ctx.session.id))
    Process.exit(pid, :kill)
    assert wait_for(fn -> GenServer.whereis(Server.via(ctx.session.id)) not in [nil, pid] end)
    :sys.get_state(GenServer.whereis(Server.via(ctx.session.id)), 60_000)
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

  describe "an agent that runs with no claim file" do
    # As the release before leaves one when it is updated in the middle of
    # a start.
    setup ctx do
      {:ok, _} = say(ctx, "the brief")
      slow(ctx, "new-session", "after")
      ctx.set.(start_timeout: 20_000)
      runtime = Path.join(Joseph.Paths.get(:runtime), ctx.session.id)

      unclaimed? = fn ->
        heard(ctx) != [] and not File.exists?(Path.join(runtime, "launch.sh")) and
          runtime |> Path.join("launch-*") |> Path.wildcard() |> Enum.each(&File.rm!/1) == :ok
      end

      stop_during(ctx, unclaimed?, fn -> Sessions.start(ctx.session.id) end)
      :ok
    end

    test "is taken over, and its brief is not known to have arrived", ctx do
      for _ <- 1..3, do: check(ctx)
      assert status(ctx) == "running"
      assert StandInAgent.starts(ctx.dir) == 1
      assert Tmux.status(ctx.session) == :running
      refute "harness_error" in types(ctx)
      assert input(ctx, "the brief") == "unconfirmed"
      assert told(ctx) == ["input_unconfirmed"]
    end

    test "says what it got when it takes the brief", ctx do
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "the brief"})
      check(ctx)

      assert input(ctx, "the brief") == "delivered"
      assert StandInAgent.starts(ctx.dir) == 1
      assert told(ctx) == []
    end
  end

  test "an agent whose launcher is slow to go on is not ended", ctx do
    bin = Path.join(ctx.dir, "bin")
    File.mkdir_p!(bin)
    rm = Path.join(bin, "rm")
    File.write!(rm, "#!/bin/sh\nsleep 2\nexec #{System.find_executable("rm")} \"$@\"\n")
    File.chmod!(rm, 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    ctx.set.(launch_wait: 500)
    {:ok, _} = say(ctx, "the brief")
    {:ok, _} = Sessions.start(ctx.session.id)
    assert status(ctx) == "running"
    assert heard?(ctx, ["the brief"])
    one_healthy_agent(ctx)
  end

  test "a start that never gets an answer is told, once", ctx do
    Application.put_env(:joseph, :waiting_after, 0)
    {:ok, _} = say(ctx, "the brief")
    ctx.set.(start_timeout: 200)
    slow(ctx, "new-session", "before")
    {:ok, _} = Sessions.start(ctx.session.id)

    for _ <- 1..4 do
      slow(ctx, "new-session", "before")
      check(ctx)
    end

    assert status(ctx) == "starting"
    assert attention(ctx) == "message_waiting"
    assert told(ctx) == ["input_waiting"]

    File.rm(Path.join(ctx.dir, "slow-new-session"))
    ctx.set.([])
    settled(ctx, "the brief", "delivered")
    assert attention(ctx) == nil
    assert heard?(ctx, ["the brief"])
  end

  describe "a message that got no answer" do
    setup ctx do
      idle(ctx)
      Application.put_env(:joseph, :waiting_after, 0)
    end

    for {command, at} <- [
          {"paste-buffer", "before"},
          {"paste-buffer", "after"},
          {"send-keys", "before"},
          {"send-keys", "after"}
        ] do
      test "at #{command} (#{at} it was done) is held, and nothing more is typed", ctx do
        {_input, _hold} = unanswered(ctx, "write x", unquote(command), unquote(at))
        {:ok, _} = say(ctx, "and y")
        Process.sleep(300)
        before = {heard(ctx), StandInAgent.box(ctx.dir)}

        for _ <- 1..3, do: check(ctx)
        Process.sleep(200)

        assert {heard(ctx), StandInAgent.box(ctx.dir)} == before
        assert input(ctx, "write x") == "unconfirmed"
        assert input(ctx, "and y") == "queued"
        assert attention(ctx) == "message_unconfirmed"
        assert told(ctx) == ["input_unconfirmed"]
      end
    end

    test "is held after a restart too, and told once", ctx do
      {_input, hold} = unanswered(ctx, "write x", "send-keys", "after")
      restart(ctx)
      for _ <- 1..2, do: check(ctx)

      assert {%{state: "unconfirmed"}, ^hold} = Sessions.unconfirmed_input(ctx.session.id)
      assert told(ctx) == ["input_unconfirmed"]
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "is held when the server stopped while it was typed", ctx do
      slow(ctx, "send-keys", "after")
      ctx.set.(timeout: 20_000)
      sent? = fn -> "write x" in heard(ctx) end
      stop_during(ctx, sent?, fn -> say(ctx, "write x") end)
      check(ctx)

      assert input(ctx, "write x") == "unconfirmed"
      assert told(ctx) == ["input_unconfirmed"]
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "is delivered once the agent says that it has it", ctx do
      {_input, hold} = unanswered(ctx, "write x", "send-keys", "after")
      {:ok, _} = say(ctx, "and y")
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "write x\n"})

      assert input(ctx, "write x") == "delivered"
      assert attention(ctx) == nil
      assert Sessions.resolve_input(ctx.session.id, hold, "send_again") == {:error, :settled}

      :ok = Sessions.signal(ctx.session.id, "turn_ended")
      settled(ctx, "and y", "delivered")
      assert heard?(ctx, ["the brief", "write x", "and y"])
    end

    test "is not settled by a prompt with other words, or by words sent twice", ctx do
      unanswered(ctx, "write x", "paste-buffer", "before")
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "write xy"})
      :ok = Sessions.signal(ctx.session.id, "turn_started")
      assert input(ctx, "write x") == "unconfirmed"

      {:ok, _} = say(ctx, "write x")
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "write x"})
      assert Enum.count(Sessions.list_inputs(ctx.session.id), &(&1.state == "unconfirmed")) == 1
    end

    test "goes in again when that is chosen, before what came after it", ctx do
      {_input, hold} = unanswered(ctx, "write x", "paste-buffer", "before")
      {:ok, _} = say(ctx, "and y")

      assert {:ok, %{state: "delivered"}} =
               Sessions.resolve_input(ctx.session.id, hold, "send_again")

      assert heard?(ctx, ["the brief", "write x"])
      assert attention(ctx) == nil
      :ok = Sessions.signal(ctx.session.id, "turn_ended")
      settled(ctx, "and y", "delivered")
      assert heard?(ctx, ["the brief", "write x", "and y"])

      # A second tap, or one on a page that is out of date.
      assert Sessions.resolve_input(ctx.session.id, hold, "send_again") == {:error, :settled}
      assert Sessions.resolve_input(ctx.session.id, hold, "drop") == {:error, :settled}
      assert length(heard(ctx)) == 3
    end

    test "is asked about again when sending it again gets no answer either", ctx do
      {_input, hold} = unanswered(ctx, "write x", "paste-buffer", "before")
      slow(ctx, "paste-buffer", "before")
      ctx.set.(timeout: 1_000)
      {:ok, _} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      ctx.set.([])
      check(ctx)

      assert {_input, again} = Sessions.unconfirmed_input(ctx.session.id)
      assert again > hold
      assert Sessions.resolve_input(ctx.session.id, hold, "drop") == {:error, :settled}
      assert told(ctx) == ["input_unconfirmed", "input_unconfirmed"]
    end

    test "is dropped when that is chosen, and the terminal is left alone", ctx do
      {_input, hold} = unanswered(ctx, "write x", "paste-buffer", "after")
      assert shows?(ctx, "write x")

      assert {:ok, %{state: "dropped"}} = Sessions.resolve_input(ctx.session.id, hold, "drop")
      assert "input_dropped" in types(ctx)
      refute "input_cancelled" in types(ctx)

      # The next one goes in as any message does, behind what is still in
      # the box, which the page says before the choice.
      assert StandInAgent.box(ctx.dir) == "write x"
      {:ok, %{state: "delivered"}} = say(ctx, " and y")
      assert heard?(ctx, ["the brief", "write x and y"])
      assert told(ctx) == ["input_unconfirmed"]
    end

    test "waits to be sent again until its first text is out of the box, told once", ctx do
      {_input, hold} = unanswered(ctx, "write x", "send-keys", "before")
      assert shows?(ctx, "write x")
      {:ok, %{state: "queued"}} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      {:ok, _} = say(ctx, "and y")
      for _ <- 1..3, do: check(ctx)

      assert StandInAgent.box(ctx.dir) == "write x"
      assert heard(ctx) == ["the brief"]
      assert attention(ctx) == "message_waiting"
      assert %{reason: "draft", input: %{body: "write x"}} = waiting(ctx)

      # A turn goes by, and it waits again.
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "typed by hand"})
      :ok = Sessions.signal(ctx.session.id, "turn_ended")
      for _ <- 1..3, do: check(ctx)
      assert attention(ctx) == "message_waiting"
      assert told(ctx) == ["input_unconfirmed", "input_waiting"]

      # The box shows a suggestion once it is empty.
      type(ctx, ["C-u"])
      settled(ctx, "write x", "delivered")
      assert attention(ctx) == nil
      assert heard?(ctx, ["the brief", "write x"])
    end

    test "says at once that it waits when it is sent again during a turn", ctx do
      # How long a message may wait before that is reported does not matter.
      Application.put_env(:joseph, :waiting_after, :timer.minutes(2))
      {_input, hold} = unanswered(ctx, "write x", "send-keys", "before")
      assert shows?(ctx, "write x")
      :ok = Sessions.signal(ctx.session.id, "turn_started", %{"prompt" => "typed by hand"})
      assert status(ctx) == "running"

      {:ok, %{state: "queued"}} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      assert attention(ctx) == "message_waiting"
      assert %{reason: "draft", input: %{body: "write x"}} = waiting(ctx)

      for _ <- 1..3, do: check(ctx)
      assert attention(ctx) == "message_waiting"
      assert Enum.count(types(ctx), &(&1 == "input_waiting")) == 1
      assert told(ctx) == ["input_unconfirmed"]

      # Joseph hears of it once it has waited for long.
      Application.put_env(:joseph, :waiting_after, 0)
      for _ <- 1..3, do: check(ctx)
      assert told(ctx) == ["input_unconfirmed", "input_waiting"]

      type(ctx, ["C-u"])
      settled(ctx, "write x", "sent")
      assert attention(ctx) == nil
      assert heard?(ctx, ["the brief", "write x"])
    end

    test "can be dropped while it waits, and what came after it goes on", ctx do
      {input, hold} = unanswered(ctx, "write x", "send-keys", "before")
      assert shows?(ctx, "write x")
      {:ok, %{state: "queued"}} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      {:ok, _} = say(ctx, "and y")
      check(ctx)
      type(ctx, ["C-u"])
      assert shows?(ctx, "")

      # It may have arrived the first time, so it is not `cancelled`.
      assert {:ok, %{state: "dropped"}} = Sessions.drop_waiting(ctx.session.id, input.seq)
      assert attention(ctx) == nil
      settled(ctx, "and y", "delivered")
      assert heard?(ctx, ["the brief", "and y"])
      assert Sessions.drop_waiting(ctx.session.id, input.seq) == {:error, :settled}
    end

    test "is not dropped once it is being typed", ctx do
      {input, hold} = unanswered(ctx, "write x", "send-keys", "before")
      assert shows?(ctx, "write x")
      {:ok, %{state: "queued"}} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      type(ctx, ["C-u"])
      assert shows?(ctx, "")

      # The choice comes while the server is at it.
      slow(ctx, "send-keys", "after")
      pid = GenServer.whereis(Server.via(ctx.session.id))
      send(pid, :check_agent)
      assert wait_for(fn -> "write x" in heard(ctx) end)
      drop = Task.async(fn -> Sessions.drop_waiting(ctx.session.id, input.seq) end)
      assert Task.await(drop, @call_timeout) == {:error, :settled}

      # The terminal gave no answer, so the user is asked again.
      check(ctx)
      assert {%{seq: seq}, again} = Sessions.unconfirmed_input(ctx.session.id)
      assert {seq, again > hold} == {input.seq, true}
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "is not asked about when the server stops before it is typed again", ctx do
      {_input, hold} = unanswered(ctx, "write x", "paste-buffer", "before")
      slow(ctx, "capture-pane", "before")
      ctx.set.(timeout: 20_000)
      read? = fn -> SlowTmux.asked?(ctx.dir, "capture-pane") end

      stop_during(ctx, read?, fn ->
        Sessions.resolve_input(ctx.session.id, hold, "send_again")
      end)

      settled(ctx, "write x", "delivered")
      assert heard?(ctx, ["the brief", "write x"])
      assert told(ctx) == ["input_unconfirmed"]
    end

    test "keeps its mark over a turn that failed, until it is settled", ctx do
      unanswered(ctx, "write x", "send-keys", "after")
      :ok = Sessions.signal(ctx.session.id, "turn_started")
      :ok = Sessions.signal(ctx.session.id, "turn_failed", %{"error" => "overloaded"})
      assert attention(ctx) == "message_unconfirmed"

      :ok = Sessions.signal(ctx.session.id, "turn_started")

      assert {:error, {:unread_input, [%{seq: seq}]}} =
               Sessions.set_status(ctx.session.id, "completed")

      :ok = Sessions.refusal_sent(ctx.session.id, [seq])
      assert input(ctx, "write x") == "delivered"
      assert attention(ctx) == nil
    end

    test "is never said to be cancelled before the agent had it", ctx do
      {input, _hold} = unanswered(ctx, "write x", "send-keys", "after")

      assert {:ok, %{state: "dropped"}} = Sessions.cancel_input(ctx.session.id, input.seq)
      refute "input_cancelled" in types(ctx)
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "leaves what a person types as it is", ctx do
      {_input, hold} = unanswered(ctx, "hi", "paste-buffer", "before")
      type(ctx, ["-l", "my own words"])
      assert shows?(ctx, "my own words")

      {:ok, _} = say(ctx, "next")
      for _ <- 1..3, do: check(ctx)
      {:ok, _} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      for _ <- 1..3, do: check(ctx)
      Process.sleep(200)

      assert StandInAgent.box(ctx.dir) == "my own words"
      assert heard(ctx) == ["the brief"]
    end

    test "approves nothing in a dialog that opened since", ctx do
      {_input, hold} = unanswered(ctx, "write x", "send-keys", "after")
      File.write!(Path.join(ctx.dir, "dialog"), "")
      assert wait_for(fn -> Tmux.capture(ctx.session) |> elem(1) =~ "Do you want to" end)

      check(ctx)
      {:ok, %{state: "queued"}} = Sessions.resolve_input(ctx.session.id, hold, "send_again")
      check(ctx)
      assert heard(ctx) == ["the brief", "write x"]
    end

    test "does not go to an agent that has gone and is brought back", ctx do
      unanswered(ctx, "write x", "send-keys", "after")
      :ok = Tmux.kill(ctx.session)
      {:ok, _} = say(ctx, "and y")
      for _ <- 1..3, do: check(ctx)

      assert StandInAgent.starts(ctx.dir) == 1
      assert input(ctx, "write x") == "unconfirmed"
      assert input(ctx, "and y") == "queued"
    end
  end

  test "a message goes in as it always did when tmux answers", ctx do
    log =
      capture_log(fn ->
        idle(ctx)
        {:ok, _} = say(ctx, "one")
        assert heard?(ctx, ["the brief", "one"])
        :ok = Sessions.signal(ctx.session.id, "turn_ended")
        # As on a release that never read the screen: it is not asked for.
        slow(ctx, "capture-pane", "before")
        {:ok, _} = say(ctx, "two")
        assert heard?(ctx, ["the brief", "one", "two"])
        refute SlowTmux.asked?(ctx.dir, "capture-pane")
      end)

    refute log =~ "did not answer in time"
    refute "input_held" in types(ctx)
    one_healthy_agent(ctx)
  end
end
