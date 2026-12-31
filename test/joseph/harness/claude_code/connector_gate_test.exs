defmodule Joseph.Harness.ClaudeCode.ConnectorGateTest do
  # The installed Claude Code, launched by the adapter with the settings it
  # writes, against a stand-in for the Messages API and a stand-in
  # connector that writes down each call it is given. The gate is the
  # `joseph` command's own code and asks this test's server. Nothing here
  # leaves the machine or reads the user's own Claude Code settings.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.{ClaudeCode, Fake, Tmux}
  alias Joseph.Sessions

  @moduletag :claude_code
  @moduletag :capture_log
  @moduletag timeout: 120_000

  @support Path.expand("../../../support/claude_code", __DIR__)
  @input %{"text" => "Half an hour of review"}

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    dir = Path.join(System.tmp_dir!(), "joseph-gate-#{System.unique_integer([:positive])}")
    for name <- ~w(work config home runtime), do: File.mkdir_p!(Path.join(dir, name))
    File.chmod!(Path.join(dir, "runtime"), 0o700)
    File.write!(Path.join(dir, "receipts"), "")

    config = Joseph.Paths.get(:config)
    File.mkdir_p!(config)

    File.write!(Joseph.Policy.path(), """
    ---
    connectors:
      - server: timesheet
        label: Timesheet
        read: [list_entries]
    ---
    """)

    # The connector is in the user's scope, as `claude mcp add` puts it.
    connector = %{
      command: System.find_executable("node"),
      args: [Path.join(@support, "connector.mjs")],
      env: %{RECEIPTS: Path.join(dir, "receipts")}
    }

    File.write!(
      Path.join(dir, "config/.claude.json"),
      Jason.encode!(%{hasCompletedOnboarding: true, mcpServers: %{timesheet: connector}})
    )

    socket = socket_path()
    start_supervised!({Joseph.MCP.Server, socket: socket})

    session = create_session(%{harness: "claude-code"})
    {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
    {:ok, _} = Sessions.start(session.id)

    on_exit(fn ->
      Tmux.kill(session)
      Application.delete_env(:joseph, ClaudeCode)
      File.rm_rf!(config)
      File.rm_rf!(dir)
    end)

    %{dir: dir, socket: socket, session: session}
  end

  defp script(path, lines) do
    File.write!(path, Enum.join(["#!/bin/sh" | lines], "\n") <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  # Starts the agent, whose only act is one call to `tool`.
  defp launch(%{dir: dir, socket: socket, session: session}, tool) do
    port = api(dir, %{name: "mcp__timesheet__" <> tool, input: @input})
    ebins = Enum.map_join(:code.get_path(), " ", &"-pa '#{&1}'")

    # Only what is named here reaches Claude Code, so no login does. The
    # shell stays, because tmux ends a pane once nothing has it open.
    claude =
      script(Path.join(dir, "claude"), [
        "env -i PATH=\"$PATH\" HOME='#{dir}/home' TMPDIR='#{dir}' " <>
          "CLAUDE_CONFIG_DIR='#{dir}/config' " <>
          "ANTHROPIC_BASE_URL=http://127.0.0.1:#{port} ANTHROPIC_API_KEY=made-up " <>
          "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 " <>
          "ENABLE_TOOL_SEARCH=false JOSEPH_MCP_SOCKET=\"$JOSEPH_MCP_SOCKET\" " <>
          "JOSEPH_MCP_TOKEN=\"$JOSEPH_MCP_TOKEN\" " <>
          "'#{System.find_executable("claude")}' -p \"$@\" > '#{dir}/out' 2>&1 < /dev/null"
      ])

    cli =
      script(Path.join(dir, "joseph"), [
        "export JOSEPH_CLI_COMMAND=\"$1\" JOSEPH_CLI_ARG=\"$2\"",
        "exec '#{System.find_executable("elixir")}' #{ebins} -e 'Joseph.CLI.main()'"
      ])

    Application.put_env(:joseph, ClaudeCode,
      command: claude,
      config_file: Path.join(dir, "config/.claude.json"),
      managed_dir: Path.join(dir, "managed")
    )

    context = %{
      cwd: Path.join(dir, "work"),
      trust_dir: Path.join(dir, "work"),
      runtime_dir: Path.join(dir, "runtime"),
      env: %{
        "JOSEPH_MCP_SOCKET" => socket,
        "JOSEPH_MCP_TOKEN" => Joseph.MCP.token(session.id)
      },
      cli: cli,
      instructions: "Be a worker.",
      connectors: Joseph.Preferences.connectors()
    }

    assert {:ok, _native_id} = ClaudeCode.start(session, "Go.", context)
  end

  # The stand-in API ends when its port is closed, which the end of the
  # test does.
  defp api(dir, call) do
    Port.open({:spawn_executable, System.find_executable("node")}, [
      :binary,
      args: [Path.join(@support, "api.mjs")],
      env:
        for {name, value} <- [
              CALL: Jason.encode!(call),
              PORT_FILE: Path.join(dir, "port"),
              RESULTS: Path.join(dir, "results")
            ] do
          {to_charlist(name), to_charlist(value)}
        end
    ])

    wait_for(dir, fn -> read(dir, "port") end)
  end

  defp read(dir, name) do
    case File.read(Path.join(dir, name)) do
      {:ok, text} when text != "" -> text
      _ -> nil
    end
  end

  defp receipts(dir) do
    dir |> Path.join("receipts") |> File.stream!() |> Enum.map(&Jason.decode!/1)
  end

  # Waits for up to a minute, which only a failing test does.
  defp wait_for(dir, fun, attempts \\ 600) do
    case fun.() do
      empty when empty in [nil, false, []] and attempts > 0 ->
        Process.sleep(100)
        wait_for(dir, fun, attempts - 1)

      empty when empty in [nil, false, []] ->
        flunk("Nothing came. Claude Code said: #{read(dir, "out")}")

      result ->
        result
    end
  end

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  # The agent's process has ended, so nothing more can be sent.
  defp ended(%{dir: dir, session: session}) do
    wait_for(dir, fn -> ClaudeCode.status(session) != :running end)
  end

  defp request(%{dir: dir, session: session}) do
    [event] = wait_for(dir, fn -> Sessions.pending_permissions(session.id) end)
    event
  end

  test "sends nothing before the person allows it, and then once, as the card showed it",
       %{dir: dir, session: session} = context do
    launch(context, "create_entry")
    event = request(context)

    assert %{tool: "create_entry", via: "Timesheet", rows: [{:text, "text", shown}]} =
             JosephWeb.PermissionView.build(event.payload)

    Process.sleep(1_000)
    assert receipts(dir) == []

    :ok = Sessions.answer_permission(session.id, event.seq, :allow, %{sender: "user"})
    ended(context)

    assert receipts(dir) == [%{"name" => "create_entry", "input" => %{"text" => shown}}]
    refute "unapproved_call" in types(session)
  end

  test "sends nothing when the person refuses, and the agent is told what they said",
       %{dir: dir, session: session} = context do
    launch(context, "create_entry")
    event = request(context)
    :ok = Sessions.answer_permission(session.id, event.seq, {:deny, "Not today."})
    ended(context)

    assert receipts(dir) == []
    assert read(dir, "results") =~ "Not today."
    refute "unapproved_call" in types(session)
  end

  test "lets a tool on the read list through with nobody asked",
       %{dir: dir, session: session} = context do
    launch(context, "list_entries")
    ended(context)

    assert receipts(dir) == [%{"name" => "list_entries", "input" => @input}]
    refute "permission_requested" in types(session)
    refute "unapproved_call" in types(session)
  end
end
