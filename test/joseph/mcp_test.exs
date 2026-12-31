defmodule Joseph.MCPTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP
  alias Joseph.MCP.{Bridge, Protocol}
  alias Joseph.Sessions

  setup do
    stop_sessions_on_exit()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id})
    %{coordinator: coordinator, worker: worker}
  end

  defp rpc(caller, method, params \\ %{}, id \\ 1) do
    %{jsonrpc: "2.0", id: id, method: method, params: params}
    |> Jason.encode!()
    |> Protocol.handle_line(caller)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end

  defp call_tool(caller, name, arguments) do
    rpc(caller, "tools/call", %{name: name, arguments: arguments})
  end

  defp tool_names(caller) do
    %{"result" => %{"tools" => tools}} = rpc(caller, "tools/list")
    Enum.map(tools, & &1["name"])
  end

  describe "protocol" do
    test "initialize agrees a version and announces tools", %{worker: worker} do
      assert %{"id" => 7, "result" => result} =
               rpc(worker, "initialize", %{protocolVersion: "2025-03-26"}, 7)

      assert result["protocolVersion"] == "2025-03-26"
      assert result["capabilities"] == %{"tools" => %{"listChanged" => true}}
      assert result["serverInfo"]["name"] == "joseph"

      assert %{"result" => %{"protocolVersion" => "2025-06-18"}} =
               rpc(worker, "initialize", %{protocolVersion: "1999-01-01"})
    end

    test "notifications get no answer", %{worker: worker} do
      line = Jason.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})
      assert Protocol.handle_line(line, worker) == nil
    end

    test "bad input gets a JSON-RPC error", %{worker: worker} do
      assert %{"error" => %{"code" => -32_700}, "id" => nil} =
               "{nope" |> Protocol.handle_line(worker) |> IO.iodata_to_binary() |> Jason.decode!()

      assert %{"error" => %{"code" => -32_601}} = rpc(worker, "resources/list")
    end

    test "a caller without a session can only ping" do
      assert %{"result" => %{}} = rpc(nil, "ping")
      assert %{"error" => %{"code" => -32_001}} = rpc(nil, "tools/list")
      assert %{"error" => %{"code" => -32_001}} = rpc(nil, "initialize")
    end
  end

  describe "tools by role" do
    test "Joseph gets task, link, schedule, subscription, history, memory, widget and icon tools and the phone's location only",
         %{
           coordinator: coordinator
         } do
      assert tool_names(coordinator) ==
               ~w(start_task list_tasks get_task read_task_log send_to_task cancel_task archive_task
                  notify_user needs_you react_to_user list_topics rename_topic move_messages tag_messages
                  promote_workspace list_repos get_phone_location get_usage list_artefacts
                  create_schedule list_schedules get_schedule pause_schedule delete_schedule
                  list_conversations read_conversation search_conversations memory
                  widget_schema create_widget update_widget delete_widget restore_widget
                  set_widget_data append_widget_data remove_widget_data arrange_widgets
                  list_widgets get_widget apply_widget_request set_workspace_icon
                  clear_workspace_icon link_tasks unlink_tasks resume_chain end_chain
                  list_subscriptions)
    end

    test "a worker gets reporting tools, reads and asks for widgets, and messages its peers", %{
      worker: worker
    } do
      assert tool_names(worker) ==
               ~w(report_progress request_input report_waiting complete_task fail_task
                  widget_schema get_widget request_widget_change send_message list_peers)
    end

    test "the phone's location is asked for by Joseph's session and nobody else", %{
      coordinator: coordinator,
      worker: worker
    } do
      # No token, or an empty one, is no session at all.
      assert {:error, :unauthorised} = MCP.authenticate("")
      assert {:error, :unauthorised} = MCP.authenticate(nil)

      assert %{"error" => %{"code" => -32_001}} =
               rpc(nil, "tools/call", %{name: "get_phone_location", arguments: %{}})

      # A task's session and a long-running one have no such tool.
      ops = running_session(%{kind: "long-running", name: "ops", parent_id: coordinator.id})
      assert MCP.role(ops) == :ops

      for caller <- [worker, ops] do
        refute "get_phone_location" in tool_names(caller)
        assert %{"error" => %{"code" => -32_602}} = call_tool(caller, "get_phone_location", %{})
      end

      # Joseph's is let through to the answer, which is that there is no phone.
      assert %{"result" => %{"isError" => true}} =
               call_tool(coordinator, "get_phone_location", %{})
    end

    test "a tool outside the caller's role cannot be called", %{worker: worker} do
      assert %{"error" => %{"code" => -32_602}} = call_tool(worker, "start_task", %{brief: "x"})
      assert length(Sessions.list_sessions()) == 2
    end
  end

  describe "tool calls" do
    test "Joseph starts a task and the worker reports back", %{coordinator: coordinator} do
      assert %{"result" => %{"isError" => false, "structuredContent" => %{"task" => task}}} =
               call_tool(coordinator, "start_task", %{brief: "Fix ticket X", name: "fix-x"})

      assert task["status"] == "running"
      new_worker = Sessions.get_session(task["id"])
      assert new_worker.parent_id == coordinator.id

      assert %{"result" => %{"isError" => false}} =
               call_tool(new_worker, "complete_task", %{outcome: "Fixed", changes: ["a.ex"]})

      assert %{"result" => %{"structuredContent" => %{"task" => %{"status" => "completed"}}}} =
               call_tool(coordinator, "get_task", %{task_id: task["id"]})

      assert %{"result" => %{"structuredContent" => %{"tasks" => tasks}}} =
               call_tool(coordinator, "list_tasks", %{status: "completed"})

      assert Enum.map(tasks, & &1["id"]) == [task["id"]]
    end

    test "list_tasks and get_task give when a task started and ended and how long it ran",
         %{coordinator: coordinator} do
      %{"result" => %{"structuredContent" => %{"task" => %{"id" => id}}}} =
        call_tool(coordinator, "start_task", %{brief: "Fix ticket X"})

      assert %{"result" => %{"structuredContent" => %{"task" => open}}} =
               call_tool(coordinator, "get_task", %{task_id: id})

      assert {:ok, _started, 0} = DateTime.from_iso8601(open["started_at"])
      assert open["ended_at"] == nil
      assert is_integer(open["duration_seconds"])

      # The total is from the start to the end, whenever it is asked for.
      started = ~U[2026-12-01 10:00:00.000000Z]
      ended = ~U[2026-12-01 10:12:30.000000Z]
      {:ok, _} = Joseph.Tasks.complete_task(Sessions.get_session(id), %{outcome: "Fixed"})

      Repo.update_all(from(s in Sessions.Session, where: s.id == ^id),
        set: [started_at: started, ended_at: ended]
      )

      assert %{"result" => %{"structuredContent" => %{"tasks" => [done]}}} =
               call_tool(coordinator, "list_tasks", %{status: "completed", full: true})

      assert done["started_at"] == DateTime.to_iso8601(started)
      assert done["ended_at"] == DateTime.to_iso8601(ended)
      assert done["duration_seconds"] == 750

      # A task that closed before it started has no duration.
      Repo.update_all(from(s in Sessions.Session, where: s.id == ^id), set: [started_at: nil])

      assert %{"result" => %{"structuredContent" => %{"task" => never}}} =
               call_tool(coordinator, "get_task", %{task_id: id})

      assert never["started_at"] == nil
      assert never["duration_seconds"] == nil
    end

    test "start_task says which harnesses, models and effort levels there are",
         %{coordinator: coordinator} do
      %{"result" => %{"tools" => tools}} = rpc(coordinator, "tools/list")
      start_task = Enum.find(tools, &(&1["name"] == "start_task"))

      assert start_task["description"] =~ "- claude-code. Models: fable, opus, sonnet, haiku"
      assert start_task["description"] =~ "Effort levels: low, medium, high, xhigh, max."

      assert %{"harness" => _, "model" => _, "effort" => _} =
               start_task["inputSchema"]["properties"]
    end

    test "start_task says what workspace a task gets when it names none",
         %{coordinator: coordinator} do
      workspace = fn ->
        %{"result" => %{"tools" => tools}} = rpc(coordinator, "tools/list")
        start_task = Enum.find(tools, &(&1["name"] == "start_task"))
        start_task["inputSchema"]["properties"]["workspace"]["description"]
      end

      assert workspace.() =~ "Leave out for an empty scratch directory"

      File.mkdir_p!(Joseph.Paths.get(:config))
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
      File.write!(Joseph.Policy.path(), "---\nworkspaces:\n  default: none\n---\n")

      assert workspace.() =~ "Leave out for no workspace at all"
      refute workspace.() =~ "scratch directory"
    end

    test "tasks give their harness, model and effort", %{coordinator: coordinator, worker: worker} do
      assert %{"result" => %{"isError" => false, "structuredContent" => %{"task" => task}}} =
               call_tool(coordinator, "start_task", %{brief: "a", model: "opus", effort: "high"})

      assert %{"result" => %{"structuredContent" => %{"task" => task}}} =
               call_tool(coordinator, "get_task", %{task_id: task["id"]})

      assert %{"harness" => "claude-code", "model" => "opus", "effort" => "high"} = task
      assert %{"model_in_use" => nil, "effort_in_use" => nil} = task

      :ok = Sessions.signal(task["id"], "turn_ended", %{"model" => "claude-opus-5-5"})

      assert %{"result" => %{"structuredContent" => %{"task" => task}}} =
               call_tool(coordinator, "get_task", %{task_id: task["id"]})

      assert %{"model" => "opus", "model_in_use" => "claude-opus-5-5"} = task

      # A session launched with neither, as every one was before they were recorded.
      assert %{"result" => %{"structuredContent" => %{"tasks" => tasks}}} =
               call_tool(coordinator, "list_tasks", %{full: true})

      assert %{"model" => "default", "effort" => "default", "model_in_use" => nil} =
               Enum.find(tasks, &(&1["id"] == worker.id))
    end

    test "a model or effort the harness does not take is refused in words",
         %{coordinator: coordinator} do
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               call_tool(coordinator, "start_task", %{brief: "a", effort: "extreme"})

      assert Jason.decode!(text) == %{
               "error" =>
                 "the claude-code harness has no effort level called extreme. " <>
                   "Effort levels: low, medium, high, xhigh, max."
             }

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               call_tool(coordinator, "start_task", %{brief: "a", model: "gpt-9"})

      assert Jason.decode!(text)["error"] =~ "the claude-code harness has no model called gpt-9"

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               call_tool(coordinator, "start_task", %{brief: "a", harness: "codex"})

      assert Jason.decode!(text)["error"] ==
               "no harness called codex is configured. The harnesses are: claude-code"
    end

    test "refusals come back as tool errors", %{coordinator: coordinator, worker: worker} do
      assert %{
               "result" => %{
                 "isError" => true,
                 "content" => [%{"type" => "text", "text" => text}]
               }
             } =
               call_tool(coordinator, "get_task", %{task_id: coordinator.id})

      assert Jason.decode!(text) == %{"error" => "no such task"}

      assert %{"result" => %{"isError" => true}} = call_tool(coordinator, "start_task", %{})

      assert %{"result" => %{"isError" => true}} =
               call_tool(coordinator, "archive_task", %{task_id: worker.id})
    end
  end

  describe "tokens" do
    test "name the session they were issued for", %{worker: worker} do
      assert {:ok, session} = worker.id |> MCP.token() |> MCP.authenticate()
      assert session.id == worker.id

      assert {:error, :unauthorised} = MCP.authenticate("forged")
      assert {:error, :unauthorised} = Ecto.UUID.generate() |> MCP.token() |> MCP.authenticate()
    end
  end

  describe "socket and bridge" do
    setup do
      socket = socket_path()
      start_supervised!({MCP.Server, socket: socket})
      %{socket: socket}
    end

    defp bridge(socket, token, requests) do
      {:ok, input} = StringIO.open(Enum.map_join(requests, &(Jason.encode!(&1) <> "\n")))
      {:ok, output} = StringIO.open("")

      assert :ok = Bridge.run(socket: socket, token: token, input: input, output: output)

      {_, written} = StringIO.contents(output)
      written |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end

    test "the socket is private to its owner", %{socket: socket} do
      assert Bitwise.band(File.stat!(socket).mode, 0o777) == 0o600
    end

    test "a worker reports progress through the bridge", %{socket: socket, worker: worker} do
      replies =
        bridge(socket, MCP.token(worker.id), [
          %{
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: %{protocolVersion: "2025-06-18"}
          },
          %{jsonrpc: "2.0", method: "notifications/initialized"},
          %{jsonrpc: "2.0", id: 2, method: "tools/list"},
          %{
            jsonrpc: "2.0",
            id: 3,
            method: "tools/call",
            params: %{name: "report_progress", arguments: %{message: "halfway"}}
          }
        ])

      assert [%{"id" => 1}, %{"id" => 2, "result" => %{"tools" => tools}}, %{"id" => 3} = call] =
               replies

      assert length(tools) == 10
      assert call["result"]["isError"] == false
      assert List.last(Sessions.list_events(worker.id)).type == "progress"
    end

    # The bridge as an agent runs it: a process of its own, with the
    # requests on its standard input.
    defp bridge_process(socket, token, requests) do
      file = Path.join(System.tmp_dir!(), "joseph-bridge-#{System.unique_integer([:positive])}")
      # A request that is already a line of JSON goes in as it is.
      lines = Enum.map(requests, &if(is_binary(&1), do: &1, else: Jason.encode!(&1)))
      File.write!(file, Enum.map_join(lines, &(&1 <> "\n")))
      on_exit(fn -> File.rm(file) end)

      paths =
        Enum.flat_map([:joseph, :jason], &["-pa", Path.join(Application.app_dir(&1), "ebin")])

      code =
        "Joseph.MCP.Bridge.run(socket: System.fetch_env!(\"BRIDGE_SOCKET\"), token: System.fetch_env!(\"BRIDGE_TOKEN\"))"

      {written, 0} =
        System.cmd(
          "sh",
          ["-c", ~s(exec "$0" "$@" < "$BRIDGE_INPUT"), System.find_executable("elixir")] ++
            paths ++ ["-e", code],
          env: [{"BRIDGE_SOCKET", socket}, {"BRIDGE_TOKEN", token}, {"BRIDGE_INPUT", file}]
        )

      written |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    end

    test "text outside Latin-1 passes through the bridge's standard input and output",
         %{socket: socket, worker: worker} do
      message = "Halfway… 進捗 – naïve"

      replies =
        bridge_process(socket, MCP.token(worker.id), [
          %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{name: "report_progress", arguments: %{message: message}}
          },
          %{jsonrpc: "2.0", id: 2, method: "tools/list"}
        ])

      # The bridge used to stop at the first such character, so the call
      # got no answer and neither did anything after it.
      assert [%{"id" => 1, "result" => result}, %{"id" => 2, "result" => %{"tools" => _}}] =
               replies

      assert result["isError"] == false
      assert [%{"text" => text}] = result["content"]
      assert text =~ message
      assert List.last(Sessions.list_events(worker.id)).payload["message"] == message
    end

    # Emoji are four bytes each in UTF-8, far outside Latin-1, and some
    # are several code points held together by joiners.
    test "emoji pass through the bridge in a tool call and in its result",
         %{socket: socket, coordinator: coordinator} do
      {:ok, _} = Sessions.set_status(coordinator.id, "idle")

      {:ok, %{state: "delivered"}} =
        Sessions.send_input(coordinator.id, %{body: "Ship it 🚀 at once", sender: "user"})

      call = fn id, name, arguments ->
        %{
          jsonrpc: "2.0",
          id: id,
          method: "tools/call",
          params: %{name: name, arguments: arguments}
        }
      end

      question = "Merge it? 👨‍👩‍👧 are waiting 🏳️‍🌈"
      options = [%{emoji: "👍🏽", label: "Yes ✅"}, "👎"]

      replies =
        bridge_process(socket, MCP.token(coordinator.id), [
          call.(1, "react_to_user", %{emoji: "👍🏽"}),
          call.(2, "notify_user", %{message: question, reactions: options}),
          # An agent may also write an emoji as a pair of escapes.
          Jason.encode!(call.(3, "react_to_user", %{emoji: "🎉"}), escape: :unicode_safe),
          call.(4, "react_to_user", %{emoji: "not an emoji 🙂"}),
          %{jsonrpc: "2.0", id: 5, method: "tools/list"}
        ])

      assert [
               %{"id" => 1, "result" => reacted},
               %{"id" => 2, "result" => asked},
               %{"id" => 3, "result" => escaped},
               %{"id" => 4, "result" => refused},
               %{"id" => 5, "result" => %{"tools" => tools}}
             ] = replies

      # The call arrived whole, and the result came back whole.
      assert reacted["isError"] == false

      assert %{"emoji" => "👍🏽", "quote" => "Ship it 🚀 at once"} =
               reacted["structuredContent"]["event"]["payload"]

      assert [%{"text" => text}] = reacted["content"]
      assert text =~ "👍🏽"
      assert text =~ "Ship it 🚀 at once"

      assert asked["isError"] == false

      assert %{"seq" => asked_seq, "topics" => _} = asked["structuredContent"]
      asked_event = Enum.find(Sessions.list_events(coordinator.id), &(&1.seq == asked_seq))

      assert %{
               "message" => ^question,
               "reactions" => [
                 %{"emoji" => "👍🏽", "label" => "Yes ✅"},
                 %{"emoji" => "👎", "label" => nil}
               ]
             } = asked_event.payload

      assert escaped["structuredContent"]["event"]["payload"]["emoji"] == "🎉"

      assert refused["isError"] == true
      assert refused["structuredContent"]["error"] =~ ~s("not an emoji 🙂" is not one)

      # A tool's description holds an emoji too.
      assert Enum.find(tools, &(&1["name"] == "react_to_user"))["inputSchema"]["properties"][
               "emoji"
             ]["description"] =~ "👍"

      # What the server stored is what the agent sent.
      events = Sessions.list_events(coordinator.id)

      assert ["👍🏽", "🎉"] ==
               for(%{type: "reacted_to_user", payload: payload} <- events, do: payload["emoji"])

      assert [%{payload: %{"message" => ^question}}] =
               Enum.filter(events, &(&1.type == "user_notified"))
    end

    test "a bad token is refused on every request", %{socket: socket} do
      assert [%{"id" => 1, "error" => %{"code" => -32_001}}] =
               bridge(socket, "forged", [%{jsonrpc: "2.0", id: 1, method: "tools/list"}])
    end

    test "a second server cannot take a socket that is in use", %{socket: socket} do
      Process.flag(:trap_exit, true)

      assert {:error, {:mcp_socket, ^socket, :in_use}} =
               MCP.Listener.start_link(socket: socket, connection_supervisor: self())
    end
  end
end
