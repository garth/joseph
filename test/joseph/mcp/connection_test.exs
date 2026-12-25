defmodule Joseph.MCP.ConnectionTest do
  # What a connection does when a request fails under it, and what of that
  # reaches the log.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP
  alias Joseph.MCP.Connection
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  @body "the-text-of-a-request"
  @header "Authorization: Bearer the-token-in-a-header"

  setup do
    stop_sessions_on_exit()
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id})
    path = socket_path()
    start_supervised!({MCP.Server, socket: path})
    %{coordinator: coordinator, worker: worker, path: path}
  end

  # A connection, with its process, which is the newest one there is.
  defp connect(path) do
    before = connections()

    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 999_999])

    {socket, wait_for(fn -> List.first(connections() -- before) end)}
  end

  defp connections do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        dictionary[:"$initial_call"] == {Connection, :init, 1},
        do: pid
  end

  defp wait_for(fun, tries \\ 200) do
    cond do
      found = fun.() -> found
      tries == 0 -> flunk("waited in vain")
      true -> Process.sleep(10) && wait_for(fun, tries - 1)
    end
  end

  defp hello(socket, token), do: send_line(socket, %{token: token})
  defp send_line(socket, message), do: :gen_tcp.send(socket, Jason.encode!(message) <> "\n")

  defp request(socket, method, params \\ %{}, timeout \\ 10_000) do
    :ok = send_line(socket, rpc(method, params))
    {:ok, line} = :gen_tcp.recv(socket, 0, timeout)
    Jason.decode!(line)
  end

  defp rpc(method, params), do: %{jsonrpc: "2.0", id: 1, method: method, params: params}

  defp call_tool(socket, name, arguments),
    do: request(socket, "tools/call", %{name: name, arguments: arguments})

  defp refute_secrets(log, token) do
    for secret <- [token, @body, "the-token-in-a-header"], do: refute(log =~ secret, log)
  end

  # Ended this many seconds ago.
  defp ended(session, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds)
    Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [ended_at: at])
  end

  test "a connection that crashes with a token line in hand logs none of it",
       %{worker: worker, path: path} do
    token = MCP.token(worker.id)

    log =
      capture_log(fn ->
        {socket, pid} = connect(path)
        ref = Process.monitor(pid)
        :sys.replace_state(pid, &%{&1 | buffer: :broken})
        hello(socket, token)
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
        refute reason == :normal
        Process.sleep(50)
      end)

    assert log =~ "terminating"
    refute_secrets(log, token)
  end

  test "a connection that crashes with a request in hand logs none of it",
       %{worker: worker, path: path} do
    token = MCP.token(worker.id)

    log =
      capture_log(fn ->
        {socket, pid} = connect(path)
        hello(socket, token)
        assert %{"result" => %{}} = request(socket, "ping")
        ref = Process.monitor(pid)
        :sys.replace_state(pid, &%{&1 | buffer: {token, @header}})

        send_line(socket, %{
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: %{name: "report_progress", arguments: %{message: @body, header: @header}}
        })

        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
        refute reason == :normal
        Process.sleep(50)
      end)

    assert log =~ "terminating"
    refute_secrets(log, token)
  end

  test "what OTP shows of a connection has no token or request in it" do
    status = %{
      state: %{phase: :rpc, buffer: @body, caller: nil, socket: nil},
      message: {:tcp, nil, @body},
      log: [{:in, @body}],
      reason: :normal
    }

    refute inspect(Connection.format_status(status)) =~ @body
  end

  test "a call the session is too slow for ends in an error, and the connection lives on",
       %{worker: worker, path: path} do
    token = MCP.token(worker.id)
    [{session, _}] = Registry.lookup(Sessions.Registry, worker.id)
    # The service's level: at debug, Ecto prints what it writes to the database.
    Logger.configure(level: :info)

    log =
      capture_log(fn ->
        {socket, pid} = connect(path)
        hello(socket, token)
        assert %{"result" => _} = request(socket, "ping")
        :sys.suspend(session)

        # Two requests under way at once wait for the same 5 seconds.
        {hook, _} = connect(path)
        hello(hook, token)
        params = %{event: "turn_ended", data: %{text: @body}}
        :ok = send_line(hook, %{jsonrpc: "2.0", id: 1, method: "joseph/signal", params: params})

        assert %{"result" => %{"isError" => true, "structuredContent" => %{"error" => error}}} =
                 call_tool(socket, "report_progress", %{message: @body <> @header})

        assert error =~ "took too long"
        assert error =~ "not known"

        assert {:ok, line} = :gen_tcp.recv(hook, 0, 10_000)
        assert %{"error" => %{"code" => -32_603, "message" => message}} = Jason.decode!(line)
        assert message =~ "took too long"

        :sys.resume(session)
        assert Process.alive?(pid)

        assert %{"result" => %{"isError" => false}} =
                 call_tool(socket, "report_progress", %{message: "again"})
      end)

    assert log =~ "An MCP request failed: a call to GenServer.call/3 timed out"
    refute_secrets(log, token)
  end

  test "a token that cannot be checked gets an answer that nothing was done",
       %{worker: worker, path: path} do
    {socket, pid} = connect(path)
    hello(socket, MCP.token(worker.id))
    assert %{"result" => %{}} = request(socket, "ping")
    events = Sessions.list_events(worker.id)

    log =
      capture_log(fn ->
        Repo.query!("ALTER TABLE sessions RENAME TO sessions_away")

        assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
                 call_tool(socket, "report_progress", %{message: "half way"})

        assert text =~ "nothing has changed"
        refute text =~ "not known"

        assert %{"error" => %{"code" => -32_004, "message" => message}} =
                 request(socket, "tools/list")

        assert message =~ "nothing has changed"
        Repo.query!("ALTER TABLE sessions_away RENAME TO sessions")
      end)

    assert log =~ "its token could not be checked"
    assert Sessions.list_events(worker.id) == events
    assert Process.alive?(pid)

    assert %{"result" => %{"isError" => false}} =
             call_tool(socket, "report_progress", %{message: "half way"})
  end

  test "so does one that cannot be checked as the bridge connects, until it can be",
       %{worker: worker, path: path} do
    {socket, pid} = connect(path)

    capture_log(fn ->
      Repo.query!("ALTER TABLE sessions RENAME TO sessions_away")
      hello(socket, MCP.token(worker.id))

      assert %{"error" => %{"code" => -32_004, "message" => message}} =
               request(socket, "tools/list")

      assert message =~ "nothing has changed"
      Repo.query!("ALTER TABLE sessions_away RENAME TO sessions")
    end)

    assert %{"result" => %{"isError" => false}} =
             call_tool(socket, "report_progress", %{message: "half way"})

    assert Process.alive?(pid)
  end

  describe "a completion refused for a message the agent has not read" do
    setup %{coordinator: coordinator, worker: worker} do
      {:ok, _} = Tasks.send_to_task(coordinator, worker.id, "one more thing")
      :ok
    end

    defp refused?(%{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}),
      do: text =~ "one more thing"

    defp refused?(_answer), do: false

    defp unread(worker),
      do: for(i <- Sessions.list_inputs(worker.id), i.state != "delivered", do: i)

    test "completes the next time, once the answer has been sent",
         %{worker: worker, path: path} do
      {socket, _} = connect(path)
      hello(socket, MCP.token(worker.id))
      assert refused?(call_tool(socket, "complete_task", %{outcome: "done"}))

      assert %{"result" => %{"isError" => false}} =
               call_tool(socket, "complete_task", %{outcome: "done"})

      assert Sessions.get_session(worker.id).status == "completed"
    end

    test "is refused with it again when the answer could not be sent",
         %{worker: worker, path: path} do
      {socket, _} = connect(path)
      hello(socket, MCP.token(worker.id))

      line =
        Jason.encode!(rpc("tools/call", %{name: "complete_task", arguments: %{outcome: "x"}}))

      session = Sessions.get_session(worker.id)

      assert :ok = Joseph.MCP.Protocol.serve(line, session, fn _reply -> {:error, :closed} end)
      assert [%{body: "one more thing"}] = unread(worker)

      assert refused?(call_tool(socket, "complete_task", %{outcome: "done"}))
      # The connection has done with a line before it takes the next.
      assert %{"result" => %{}} = request(socket, "ping")
      assert unread(worker) == []
    end

    test "logs why when it cannot be marked as read, and gives it again",
         %{worker: worker} do
      line =
        Jason.encode!(rpc("tools/call", %{name: "complete_task", arguments: %{outcome: "x"}}))

      session = Sessions.get_session(worker.id)
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, worker.id)

      log =
        capture_log(fn ->
          assert :ok =
                   Joseph.MCP.Protocol.serve(line, session, fn _reply ->
                     :sys.suspend(pid)
                     :ok
                   end)

          :sys.resume(pid)
        end)

      assert log =~ "could not be marked as read"
      refute log =~ "one more thing"
    end
  end

  describe "a token whose session is over" do
    test "still works for a completion repeated soon after", %{worker: worker, path: path} do
      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      {socket, _} = connect(path)
      hello(socket, MCP.token(worker.id))

      assert %{"result" => %{"isError" => false}} =
               call_tool(socket, "complete_task", %{outcome: "done"})

      assert %{"result" => %{"isError" => true}} =
               call_tool(socket, "report_progress", %{message: "more"})
    end

    test "is refused ten minutes later, on a new connection and on an old one",
         %{worker: worker, path: path} do
      token = MCP.token(worker.id)
      {old, _} = connect(path)
      hello(old, token)
      assert %{"result" => %{"tools" => [_ | _]}} = request(old, "tools/list")

      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      ended(worker, 11 * 60)
      assert MCP.authenticate(token) == {:error, {:ended, worker.id}}

      {new, _} = connect(path)
      hello(new, token)

      for socket <- [old, new] do
        for {method, params} <- [
              {"initialize", %{}},
              {"tools/list", %{}},
              {"tools/call", %{name: "complete_task", arguments: %{outcome: "done"}}},
              {"joseph/login", %{}},
              {"joseph/phone_adb", %{}}
            ] do
          assert %{"error" => %{"code" => -32_001}} = request(socket, method, params)
        end

        # The hooks of an agent left open show no error, and record nothing.
        events = Sessions.list_events(worker.id)
        assert %{"result" => %{}} = request(socket, "joseph/signal", %{event: "turn_ended"})

        assert %{"error" => %{"code" => -32_002, "message" => "No decision" <> _}} =
                 request(socket, "joseph/permission", %{tool_name: "Bash"})

        assert Sessions.list_events(worker.id) == events
      end
    end

    test "stops the agent when its last turn ends, however late, and does nothing else",
         %{coordinator: coordinator, path: path} do
      worker = running_session(%{harness: "claude-code", parent_id: coordinator.id})
      id = worker.id
      token = MCP.token(id)
      {old, _} = connect(path)
      hello(old, token)
      assert %{"result" => %{}} = request(old, "ping")

      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      ended(worker, 3 * 60 * 60)
      before = {Sessions.get_session(id), Sessions.list_events(id)}

      Fake.observe()
      {new, _} = connect(path)
      hello(new, token)

      data = %{"model" => "another", "effort" => "max", "native_session_id" => "another"}

      for socket <- [old, new] do
        for event <- ["ready", "turn_started", "notification", "made-up"] do
          assert %{"result" => %{}} =
                   request(socket, "joseph/signal", %{event: event, data: data})
        end

        refute_received {:harness, :stop, _, _}

        for event <- ["turn_ended", "turn_failed"] do
          assert %{"result" => %{}} =
                   request(socket, "joseph/signal", %{event: event, data: data})

          assert_received {:harness, :stop, ^id, _}
        end
      end

      assert {Sessions.get_session(id), Sessions.list_events(id)} == before
    end

    test "does nothing at all once the session is archived",
         %{coordinator: coordinator, path: path} do
      worker = running_session(%{harness: "claude-code", parent_id: coordinator.id})
      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      {:ok, _} = Tasks.archive_task(coordinator, worker.id)
      ended(worker, 11 * 60)
      before = Sessions.list_events(worker.id)

      Fake.observe()
      {socket, _} = connect(path)
      hello(socket, MCP.token(worker.id))
      assert %{"result" => %{}} = request(socket, "joseph/signal", %{event: "turn_ended"})
      refute_received {:harness, _, _, _}
      assert Sessions.list_events(worker.id) == before
    end

    test "is refused at once when the session is archived",
         %{coordinator: coordinator, worker: worker} do
      token = MCP.token(worker.id)
      {:ok, _} = Tasks.fail_task(worker, "broken")
      assert {:ok, _} = MCP.authenticate(token)
      {:ok, _} = Tasks.archive_task(coordinator, worker.id)
      assert MCP.authenticate(token) == {:error, :ended}
    end

    test "is refused for a conversation of Joseph's that has ended", %{coordinator: coordinator} do
      token = MCP.token(coordinator.id)
      {:ok, _} = Sessions.cancel(coordinator.id)
      ended(coordinator, 11 * 60)
      assert MCP.authenticate(token) == {:error, {:ended, coordinator.id}}
    end
  end

  test "a token that is not valid cannot ask for a login link, as no token can", %{path: path} do
    {socket, _} = connect(path)
    hello(socket, "made-up")
    assert %{"error" => %{"code" => -32_001}} = request(socket, "joseph/login")
    assert %{"error" => %{"code" => -32_001}} = request(socket, "joseph/phone_adb")

    {socket, _} = connect(path)
    hello(socket, "")
    assert %{"result" => %{"error" => "no_phone"}} = request(socket, "joseph/phone_adb")
  end
end
