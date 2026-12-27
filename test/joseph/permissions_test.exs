defmodule Joseph.PermissionsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.{Fake, Permission}
  alias Joseph.MCP.Protocol
  alias Joseph.Sessions
  alias Joseph.Sessions.Server

  @request %{"tool_name" => "Bash", "tool_input" => %{"command" => "git push"}}

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    on_exit(fn -> Application.delete_env(:joseph, :permission_timeout) end)
    :ok
  end

  # A session whose agent is in the middle of a turn.
  defp working_session do
    session = create_session(%{harness: "claude-code"})
    {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
    {:ok, _} = Sessions.start(session.id)
    session
  end

  # Asks from another process, as a harness hook does, and returns the
  # task and the number of the request once it is in the log.
  defp ask(session, request \\ @request) do
    task = Task.async(fn -> Sessions.request_permission(session.id, request) end)

    [event] =
      wait_for(fn ->
        case Sessions.pending_permissions(session.id) do
          [] -> nil
          events -> Enum.filter(events, &(&1.payload == request))
        end
      end)

    {task, event.seq}
  end

  defp wait_for(fun, attempts \\ 500) do
    case fun.() do
      empty when empty in [nil, false, []] and attempts > 0 ->
        Process.sleep(10)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  defp status(session), do: Sessions.get_session(session.id).status
  defp last_event(session), do: List.last(Sessions.list_events(session.id))

  defp types(session) do
    session.id |> Sessions.list_events() |> Enum.map(& &1.type)
  end

  test "a request waits for a decision and the session waits with it" do
    session = working_session()
    {task, request} = ask(session)

    assert status(session) == "waiting_input"
    assert Task.yield(task, 50) == nil

    assert [%{seq: ^request, type: "permission_requested", payload: @request}] =
             Sessions.pending_permissions(session.id)

    assert :ok = Sessions.answer_permission(session.id, request, :allow, %{sender: "user"})

    assert Task.await(task) == {:ok, %{behavior: "allow"}}
    assert status(session) == "running"
    assert Sessions.pending_permissions(session.id) == []

    assert %{type: "permission_answered", sender: "user", payload: payload} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_answered"))

    assert payload == %{"request" => request, "behavior" => "allow"}
  end

  test "a refusal carries its reason to the agent" do
    session = working_session()
    {task, request} = ask(session)

    assert :ok = Sessions.answer_permission(session.id, request, {:deny, "Not on main."})
    assert Task.await(task) == {:ok, %{behavior: "deny", message: "Not on main."}}
  end

  test "a prompt on the screen is answered there once decided, and no other request is" do
    session = working_session()
    on_screen = %{"tool_name" => "Permission needed", "screen" => true}
    {task, request} = ask(session, on_screen)

    assert :ok = Sessions.answer_permission(session.id, request, {:deny, "No."})
    assert Task.await(task) == {:ok, %{behavior: "deny", message: "No."}}

    session_id = session.id

    assert_received {:harness, :answer_prompt, ^session_id,
                     {^on_screen, %{"behavior" => "deny", "message" => "No."}}}

    {task, request} = ask(session)
    :ok = Sessions.answer_permission(session.id, request, :allow)
    assert Task.await(task) == {:ok, %{behavior: "allow"}}
    refute_received {:harness, :answer_prompt, _, _}
  end

  test "a request can only be answered once" do
    session = working_session()
    {task, request} = ask(session)

    assert :ok = Sessions.answer_permission(session.id, request, :allow)
    assert {:error, :not_pending} = Sessions.answer_permission(session.id, request, :allow)
    assert {:error, :not_pending} = Sessions.answer_permission(session.id, 999, :allow)
    assert Task.await(task) == {:ok, %{behavior: "allow"}}
  end

  test "the session carries on only when every open request is decided" do
    session = working_session()
    {first, one} = ask(session)
    {second, two} = ask(session, %{"tool_name" => "Write"})

    :ok = Sessions.answer_permission(session.id, one, :allow)
    assert status(session) == "waiting_input"

    :ok = Sessions.answer_permission(session.id, two, :allow)
    assert status(session) == "running"
    assert {:ok, _} = Task.await(first)
    assert {:ok, _} = Task.await(second)
  end

  test "input is not delivered while a request is open" do
    session = working_session()
    id = session.id
    {task, request} = ask(session)

    {:ok, _} = Sessions.send_input(id, %{body: "also this", sender: "user"})
    refute_received {:harness, :send, ^id, "also this"}

    :ok = Sessions.answer_permission(id, request, :allow)
    {:ok, _} = Task.await(task)
    refute_received {:harness, :send, ^id, "also this"}

    :ok = Sessions.signal(id, "turn_ended")
    assert_received {:harness, :send, ^id, "also this"}
  end

  test "the end of the turn expires an open request" do
    session = working_session()
    {task, request} = ask(session)

    :ok = Sessions.signal(session.id, "turn_ended")

    assert Task.await(task) == {:error, :expired}
    assert status(session) == "idle"

    assert %{payload: %{"request" => ^request, "reason" => "turn_ended"}} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))
  end

  test "cancelling the session expires an open request" do
    session = working_session()
    {task, _request} = ask(session)

    {:ok, _} = Sessions.cancel(session.id)

    assert Task.await(task) == {:error, :expired}
    assert status(session) == "cancelled"

    # It expires before the session closes, so the closing is the last
    # thing in the log.
    assert %{payload: %{"reason" => "harness_stopped"}} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))

    assert %{type: "status_changed", payload: %{"to" => "cancelled"}} = last_event(session)
  end

  test "a request nobody decides expires after the time allowed" do
    Application.put_env(:joseph, :permission_timeout, 50)
    session = working_session()

    assert Sessions.request_permission(session.id, @request) == {:error, :expired}
    assert status(session) == "running"

    assert %{type: "status_changed", payload: %{"to" => "running"}} = last_event(session)

    assert %{payload: %{"reason" => "timeout"}} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))
  end

  test "a closed session refuses a request" do
    session = working_session()
    {:ok, _} = Sessions.cancel(session.id)

    assert {:error, {:closed, "cancelled"}} = Sessions.request_permission(session.id, @request)
  end

  test "a request open when the server stopped is expired at restart" do
    session = working_session()
    {task, request} = ask(session)

    pid = GenServer.whereis(Server.via(session.id))
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert Task.await(task) == {:error, :expired}

    assert wait_for(fn -> status(session) == "running" end)
    assert Sessions.pending_permissions(session.id) == []

    assert %{payload: %{"request" => ^request, "reason" => "server_restarted"}} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))

    assert Enum.count(types(session), &(&1 == "permission_expired")) == 1
  end

  test "arrives over MCP and the answer goes back as the result" do
    session = working_session()
    # The folder, and what OpenCode's plugin says of how it got a command.
    request =
      Map.merge(@request, %{
        "cwd" => "/work/app",
        "partial" => true,
        "whole" => true,
        "requested" => "make",
        "evaluated" => ["make all"]
      })

    line =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 7,
        method: "joseph/permission",
        params: Map.put(request, "transcript_path", "/somewhere")
      })

    task =
      Task.async(fn ->
        line |> Protocol.handle_line(session) |> IO.iodata_to_binary() |> Jason.decode!()
      end)

    [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
    assert event.payload == request

    :ok = Sessions.answer_permission(session.id, event.seq, {:deny, "No."})

    assert %{"id" => 7, "result" => result} = Task.await(task)
    assert result == %{"behavior" => "deny", "message" => "No."}

    assert Permission.hook_output(result) == %{
             hookSpecificOutput: %{
               hookEventName: "PermissionRequest",
               decision: %{"behavior" => "deny", "message" => "No."}
             }
           }
  end

  test "a Copilot notification of a permission prompt arrives as a request for the screen" do
    session = working_session()

    notification = %{
      "notification_type" => "permission_prompt",
      "title" => "Permission needed",
      "message" => "Path permission needed: /etc/hostname",
      "workingDirectory" => "/work/app",
      "sessionId" => "not passed on"
    }

    assert Permission.copilot_request(%{"cwd" => "/work"})["cwd"] == "/work"
    refute Map.has_key?(Permission.copilot_request(%{"cwd" => 1}), "cwd")

    params = Permission.copilot_request(notification)
    line = Jason.encode!(%{jsonrpc: "2.0", id: 3, method: "joseph/permission", params: params})

    task =
      Task.async(fn ->
        line |> Protocol.handle_line(session) |> IO.iodata_to_binary() |> Jason.decode!()
      end)

    [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)

    assert event.payload == %{
             "tool_name" => "Permission needed",
             "tool_input" => %{"message" => "Path permission needed: /etc/hostname"},
             "cwd" => "/work/app",
             "screen" => true
           }

    :ok = Sessions.answer_permission(session.id, event.seq, :allow)
    assert %{"id" => 3, "result" => %{"behavior" => "allow"}} = Task.await(task)

    session_id = session.id
    assert_received {:harness, :answer_prompt, ^session_id, {_request, %{"behavior" => "allow"}}}
  end

  describe "a prompt on the screen" do
    @screen %{
      "tool_name" => "Permission needed",
      "tool_input" => %{"message" => "Path permission needed: /etc/hostname"},
      "screen" => true
    }

    setup do
      on_exit(fn ->
        Fake.prompt_error(nil)
        Application.delete_env(:joseph, :permission_refuse_retry)
      end)
    end

    defp restart(session) do
      pid = GenServer.whereis(Server.via(session.id))
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      wait_for(fn -> GenServer.whereis(Server.via(session.id)) end) |> :sys.get_state()
    end

    defp expiry(session) do
      Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))
    end

    test "is answered only once the answer is typed there" do
      session = working_session()
      {task, request} = ask(session, @screen)

      Fake.prompt_error(:tmux_failed)

      assert {:error, {:not_delivered, :tmux_failed}} =
               Sessions.answer_permission(session.id, request, :allow)

      # Still open, and nothing recorded as answered.
      assert [%{seq: ^request}] = Sessions.pending_permissions(session.id)
      refute "permission_answered" in types(session)
      assert status(session) == "waiting_input"
      assert Task.yield(task, 20) == nil

      Fake.prompt_error(nil)
      assert :ok = Sessions.answer_permission(session.id, request, :allow)
      assert Task.await(task) == {:ok, %{behavior: "allow"}}
      assert "permission_answered" in types(session)
    end

    test "that has gone from the screen is closed, not answered" do
      session = working_session()
      {task, request} = ask(session, @screen)

      Fake.prompt_error(:no_prompt)

      assert {:error, :prompt_gone} = Sessions.answer_permission(session.id, request, :allow)
      assert Task.await(task) == {:error, :expired}
      assert Sessions.pending_permissions(session.id) == []
      refute "permission_answered" in types(session)
      assert status(session) == "running"

      assert %{payload: %{"request" => ^request, "reason" => "prompt_gone"}} =
               Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))
    end

    test "nobody decides in time is refused on the screen" do
      Application.put_env(:joseph, :permission_timeout, 50)
      session = working_session()
      session_id = session.id

      assert Sessions.request_permission(session.id, @screen) == {:error, :expired}

      assert_received {:harness, :answer_prompt, ^session_id,
                       {%{"screen" => true}, %{"behavior" => "deny"}}}

      assert %{payload: %{"reason" => "timeout", "screen" => "refused"}} =
               Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))
    end

    test "that nobody decides is refused again later when the refusal fails for a while" do
      Application.put_env(:joseph, :permission_timeout, 50)
      Application.put_env(:joseph, :permission_refuse_retry, 20)
      session = working_session()
      session_id = session.id
      Fake.prompt_error(:tmux_failed)

      task = Task.async(fn -> Sessions.request_permission(session.id, @screen) end)
      assert_receive {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}}, 500
      assert_receive {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}}, 500

      # Still open while the refusal has not been typed.
      assert [_] = Sessions.pending_permissions(session.id)
      assert Task.yield(task, 0) == nil

      Fake.prompt_error(nil)
      assert Task.await(task) == {:error, :expired}
      assert %{payload: %{"reason" => "timeout", "screen" => "refused"}} = expiry(session)
    end

    test "that nobody decides is closed without a key when another dialog keeps showing" do
      Application.put_env(:joseph, :permission_timeout, 50)
      Application.put_env(:joseph, :permission_refuse_retry, 5)
      session = working_session()
      session_id = session.id
      Fake.prompt_error(:other_dialog)

      assert Sessions.request_permission(session.id, @screen) == {:error, :expired}
      assert %{payload: %{"reason" => "timeout", "screen" => "not_refused"}} = expiry(session)

      # Looked at again before giving up: a dialog caught while it was
      # drawn can be read a moment later.
      tries =
        for {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}} <-
              Process.info(self(), :messages) |> elem(1),
            do: 1

      assert length(tries) == 11
    end

    test "that nobody decides is refused once a dialog caught half drawn can be read" do
      Application.put_env(:joseph, :permission_timeout, 50)
      Application.put_env(:joseph, :permission_refuse_retry, 20)
      session = working_session()
      session_id = session.id
      Fake.prompt_error(:other_dialog)

      task = Task.async(fn -> Sessions.request_permission(session.id, @screen) end)
      assert_receive {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}}, 500
      assert [_] = Sessions.pending_permissions(session.id)

      Fake.prompt_error(nil)
      assert Task.await(task) == {:error, :expired}
      assert %{payload: %{"reason" => "timeout", "screen" => "refused"}} = expiry(session)
    end

    test "that nobody decides is not closed as gone when its agent cannot be checked" do
      Application.put_env(:joseph, :permission_timeout, 50)
      Application.put_env(:joseph, :permission_refuse_retry, 20)
      session = working_session()
      session_id = session.id
      Fake.prompt_error(:tmux_failed)
      Fake.exited(:unknown)

      task = Task.async(fn -> Sessions.request_permission(session.id, @screen) end)
      assert_receive {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}}, 500
      assert_receive {:harness, :answer_prompt, ^session_id, {_, %{"behavior" => "deny"}}}, 500
      assert [_] = Sessions.pending_permissions(session.id)

      Fake.prompt_error(nil)
      Fake.exited(false)
      assert Task.await(task) == {:error, :expired}
      assert %{payload: %{"reason" => "timeout", "screen" => "refused"}} = expiry(session)
    end

    test "that nobody decides is closed when its agent has gone" do
      Application.put_env(:joseph, :permission_timeout, 50)
      session = working_session()
      Fake.prompt_error(:tmux_failed)
      Fake.exited(true)

      assert Sessions.request_permission(session.id, @screen) == {:error, :expired}
      assert %{payload: %{"reason" => "timeout", "screen" => "gone"}} = expiry(session)
    end

    test "asked for while the session was not in a turn is open again after a restart" do
      session = working_session()
      :ok = Sessions.signal(session.id, "turn_ended")
      assert status(session) == "idle"

      {_task, request} = ask(session, @screen)
      assert status(session) == "idle"

      restart(session)
      assert [%{seq: ^request}] = Sessions.pending_permissions(session.id)
      refute "permission_expired" in types(session)
    end

    test "whose agent has gone by a restart is closed, and the session carries on" do
      session = working_session()
      {_task, request} = ask(session, @screen)
      assert status(session) == "waiting_input"

      Fake.exited(true)
      restart(session)

      assert Sessions.pending_permissions(session.id) == []

      assert %{payload: %{"request" => ^request, "reason" => "harness_exited"}} =
               expiry(session)

      # Its agent has gone, so it waits to be started again.
      assert status(session) == "idle"
    end

    test "stays open across a restart when its agent cannot be checked" do
      session = working_session()
      {_task, request} = ask(session, @screen)

      Fake.exited(:unknown)
      restart(session)

      assert [%{seq: ^request}] = Sessions.pending_permissions(session.id)
      refute "permission_expired" in types(session)
      assert status(session) == "waiting_input"
    end

    test "stays open across a restart, and is answered on the screen after it" do
      session = working_session()
      {task, request} = ask(session, @screen)
      {_other_task, other} = ask(session)

      pid = GenServer.whereis(Server.via(session.id))
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert Task.await(task) == {:error, :expired}

      # The request for the screen is open again; the other has expired.
      assert [%{seq: ^request}] =
               wait_for(fn ->
                 pending = Sessions.pending_permissions(session.id)
                 if "permission_expired" in types(session), do: pending
               end)

      assert status(session) == "waiting_input"

      assert %{payload: %{"request" => ^other, "reason" => "server_restarted"}} =
               Enum.find(Sessions.list_events(session.id), &(&1.type == "permission_expired"))

      assert :ok = Sessions.answer_permission(session.id, request, :allow)
      session_id = session.id

      assert_received {:harness, :answer_prompt, ^session_id,
                       {_request, %{"behavior" => "allow"}}}

      assert status(session) == "running"
    end
  end

  describe "a tool of a connector in the policy" do
    setup do
      File.mkdir_p!(Joseph.Paths.get(:config))
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)

      File.write!(Joseph.Policy.path(), """
      ---
      connectors:
        - server: timesheet_example
          label: Timesheet
          read: [list_activities]
      ---
      """)
    end

    @server %{"name" => "timesheet_example", "source" => "user"}

    defp over_mcp(session, tool, input \\ %{}, about \\ %{}) do
      params =
        Map.merge(
          %{
            "tool_name" => "mcp__timesheet_example__" <> tool,
            "tool_input" => input,
            "mcp_server" => @server
          },
          about
        )

      line = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "joseph/permission", params: params})

      Task.async(fn ->
        line |> Protocol.handle_line(session) |> IO.iodata_to_binary() |> Jason.decode!()
      end)
    end

    test "is allowed at once, with nobody asked, when it only reads" do
      session = working_session()

      assert %{"result" => %{"behavior" => "allow"}} =
               session |> over_mcp("list_activities") |> Task.await()

      assert Sessions.pending_permissions(session.id) == []
      refute "permission_requested" in types(session)
      assert status(session) == "running"
    end

    test "is put to the person under the connector's label, and runs only when allowed" do
      session = working_session()
      input = %{"description" => "Review", "duration_minutes" => 30}
      task = over_mcp(session, "create_activity", input)

      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)

      assert event.payload == %{
               "tool_name" => "mcp__timesheet_example__create_activity",
               "tool_input" => input,
               "connector" => "Timesheet",
               "connector_server" => "timesheet_example"
             }

      assert %{tool: "create_activity", via: "Timesheet"} =
               JosephWeb.PermissionView.build(event.payload)

      assert status(session) == "waiting_input"
      assert Task.yield(task, 100) == nil

      :ok = Sessions.answer_permission(session.id, event.seq, :allow)
      assert %{"result" => %{"behavior" => "allow"}} = Task.await(task)
    end

    test "asks for a tool the policy has never heard of, and a refusal is passed on" do
      session = working_session()
      task = over_mcp(session, "list_activities_and_clear")

      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
      :ok = Sessions.answer_permission(session.id, event.seq, {:deny, "No."})
      assert %{"result" => %{"behavior" => "deny", "message" => "No."}} = Task.await(task)
    end

    test "asks, and says why, for a tool on the read list whose server is not the one meant" do
      session = working_session()

      for server <- [nil, %{"name" => "timesheet_example", "source" => "project"}] do
        task = over_mcp(session, "list_activities", %{}, %{"mcp_server" => server})
        [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)

        # The card gives the server's own name, not the connector's label.
        assert event.payload["connector_unsure"]
        refute Map.has_key?(event.payload, "connector")

        assert %{via: "timesheet_example", notes: [note]} =
                 JosephWeb.PermissionView.build(event.payload)

        assert note =~ "it isn't certain that it belongs to it"
        :ok = Sessions.answer_permission(session.id, event.seq, {:deny, "No."})
        assert %{"result" => %{"behavior" => "deny"}} = Task.await(task)
      end
    end

    test "is refused with no card while the agent is in plan mode, which would drop the call" do
      session = working_session()
      about = %{"hook_event_name" => "PreToolUse", "permission_mode" => "plan"}

      assert %{"result" => %{"behavior" => "deny", "message" => message}} =
               session |> over_mcp("create_activity", %{}, about) |> Task.await()

      assert message == Permission.planning()
      refute "permission_requested" in types(session)

      assert %{"result" => %{"behavior" => "allow"}} =
               session |> over_mcp("list_activities", %{}, about) |> Task.await()
    end

    test "says so when Claude Code's own rules ask, after the gate has" do
      session = working_session()
      about = %{"hook_event_name" => "PermissionRequest"}
      task = over_mcp(session, "create_activity", %{}, about)
      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)

      assert %{notes: [note]} = JosephWeb.PermissionView.build(event.payload)
      assert note =~ "a second request for the same call"
      :ok = Sessions.answer_permission(session.id, event.seq, :allow)
      assert %{"result" => %{"behavior" => "allow"}} = Task.await(task)
    end

    test "is refused, in words for the agent, when nobody decides in time" do
      Application.put_env(:joseph, :permission_timeout, 50)
      session = working_session()

      assert %{"result" => %{"behavior" => "deny", "message" => message}} =
               session |> over_mcp("create_activity") |> Task.await()

      assert message =~ "nothing was sent to Timesheet"
      assert "permission_expired" in types(session)
    end

    test "is refused when the task has ended" do
      session = working_session()
      {:ok, _} = Sessions.cancel(session.id)

      assert %{"result" => %{"behavior" => "deny", "message" => message}} =
               session |> over_mcp("create_activity") |> Task.await()

      assert message =~ "nothing was sent"
    end

    # What `joseph permission gate` answers for a call, run as Claude Code
    # runs it: the call on standard input, and the session's token and the
    # server's socket in the environment. An allow is `{0, output}`, with
    # what was printed, and a refusal `{2, reason}`, with what went to
    # standard error and nothing printed.
    defp gate(session, socket, input) do
      System.put_env("JOSEPH_MCP_SOCKET", socket)
      System.put_env("JOSEPH_MCP_TOKEN", Joseph.MCP.token(session.id))
      Task.async(fn -> run_gate(Jason.encode!(input)) end)
    end

    defp run_gate(input) do
      said =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          printed =
            ExUnit.CaptureIO.capture_io(input, fn ->
              send(self(), {:status, Joseph.CLI.run(["permission", "gate"])})
            end)

          send(self(), {:printed, printed})
        end)

      assert_received {:status, status}
      assert_received {:printed, printed}

      case status do
        0 ->
          assert said == ""
          {0, Jason.decode!(printed)["hookSpecificOutput"]}

        2 ->
          assert printed == ""
          {2, String.trim(said)}
      end
    end

    defp gate_socket(_context) do
      before = Map.new(~w(JOSEPH_MCP_SOCKET JOSEPH_MCP_TOKEN), &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(before, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      socket = socket_path()
      start_supervised!({Joseph.MCP.Server, socket: socket})
      %{socket: socket}
    end

    @call %{
      "hook_event_name" => "PreToolUse",
      "tool_name" => "mcp__timesheet_example__create_activity",
      "tool_input" => %{"description" => "Review", "duration_minutes" => 30},
      "tool_use_id" => "toolu_made_up",
      "mcp_server" => @server
    }

    test "waits at the gate, and an allowed call is sent as the person saw it", context do
      %{socket: socket} = gate_socket(context)
      session = working_session()
      task = gate(session, socket, @call)

      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
      assert event.payload["tool_input"] == @call["tool_input"]
      assert event.payload["connector"] == "Timesheet"
      assert Task.yield(task, 100) == nil

      :ok = Sessions.answer_permission(session.id, event.seq, :allow)

      assert Task.await(task) ==
               {0,
                %{
                  "hookEventName" => "PreToolUse",
                  "permissionDecision" => "allow",
                  "updatedInput" => @call["tool_input"]
                }}
    end

    test "tells the server what was sent, which holds it against what was allowed", context do
      %{socket: socket} = gate_socket(context)
      session = working_session()
      task = gate(session, socket, @call)
      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
      :ok = Sessions.answer_permission(session.id, event.seq, :allow)
      assert {0, _output} = Task.await(task)

      sent = fn about ->
        input = @call |> Map.put("hook_event_name", "PostToolUse") |> Map.merge(about)

        # Claude Code reads what a hook prints, so it prints nothing.
        assert ExUnit.CaptureIO.capture_io(Jason.encode!(input), fn ->
                 assert Joseph.CLI.run(["permission", "sent"]) == 0
               end) == ""
      end

      sent.(%{})
      refute "unapproved_call" in types(session)

      sent.(%{"tool_input" => %{"description" => "Review", "duration_minutes" => 300}})
      assert %{type: "unapproved_call", payload: payload} = last_event(session)
      assert %{"fault" => "changed", "failed" => false} = payload
      refute inspect(payload) =~ "300"
    end

    test "is refused at the gate with what the person said, or when nobody decides", context do
      %{socket: socket} = gate_socket(context)
      session = working_session()
      task = gate(session, socket, @call)
      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
      :ok = Sessions.answer_permission(session.id, event.seq, {:deny, "Not today."})

      assert Task.await(task) == {2, "Not today."}

      Application.put_env(:joseph, :permission_timeout, 50)
      assert {2, reason} = session |> gate(socket, @call) |> Task.await()
      assert reason =~ "nothing was sent to Timesheet"
    end

    test "is refused at the gate when the server goes away while the person decides",
         context do
      %{socket: socket} = gate_socket(context)
      session = working_session()
      task = gate(session, socket, @call)
      [_event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)

      :ok = stop_supervised(Joseph.MCP.Server)

      # The agent reads the refusal and nothing about the connection.
      assert Task.await(task, 20_000) == {2, Permission.unanswered()}
    end

    test "is refused at the gate when the hook cannot make sense of the call" do
      assert run_gate("not JSON") == {2, Permission.unanswered()}

      # Anything that is not the server's decision is a refusal.
      for answer <- [nil, %{}, %{"behavior" => "ask"}, %{"behavior" => "deny"}] do
        assert Permission.gate_output(@call, answer) == {:refuse, Permission.unanswered()}
      end

      assert Permission.unanswered() =~ "nothing was sent. Do not try it again"
    end

    test "is asked about as any tool is when the policy can no longer be read" do
      File.write!(Joseph.Policy.path(), "---\nconnectors: none\n---\n")
      session = working_session()
      task = over_mcp(session, "list_activities")

      [event] = wait_for(fn -> Sessions.pending_permissions(session.id) end)
      refute Map.has_key?(event.payload, "connector")
      :ok = Sessions.answer_permission(session.id, event.seq, :allow)
      assert %{"result" => %{"behavior" => "allow"}} = Task.await(task)
    end
  end

  test "an expired request is an error over MCP" do
    Application.put_env(:joseph, :permission_timeout, 50)
    session = working_session()
    line = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "joseph/permission", params: @request})

    assert %{"error" => %{"code" => -32_002}} =
             line |> Protocol.handle_line(session) |> IO.iodata_to_binary() |> Jason.decode!()
  end
end
