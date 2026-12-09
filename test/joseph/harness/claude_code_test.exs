defmodule Joseph.Harness.ClaudeCodeTest do
  # Runs a stand-in for the claude command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{ClaudeCode, Tmux}
  alias Joseph.Sessions.Session

  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args"
  env | grep '^JOSEPH_' > "$OUT/env"
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  exec cat > "$OUT/input"
  """

  @rule String.duplicate("─", 60)

  # What Claude Code shows while it works: its empty prompt, between rules.
  @working """
  ● Running the tests

  ✻ Cooking… (12s)

  #{@rule}
  ❯ 
  #{@rule}
    ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt
  """

  @permission_prompt """
  ● Write(/tmp/outside.txt)

  #{@rule}
   Create file
   Do you want to create outside.txt?
   ❯ 1. Yes
     2. No

   Esc to cancel · Tab to amend
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-cc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "cwd"))
    File.mkdir_p!(Path.join(dir, "runtime"))

    command = Path.join(dir, "claude")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, ClaudeCode,
      command: command,
      args: ["--extra"],
      config_file: Path.join(dir, "claude.json")
    )

    session = %Session{id: Ecto.UUID.generate()}

    on_exit(fn ->
      Application.delete_env(:joseph, ClaudeCode)
      Tmux.kill(session)
      File.rm_rf!(dir)
      File.rm_rf!(Path.join(Joseph.Paths.get(:runtime), session.id))
    end)

    context = %{
      cwd: Path.join(dir, "cwd"),
      trust_dir: dir,
      runtime_dir: Path.join(dir, "runtime"),
      env: %{"OUT" => dir, "JOSEPH_MCP_TOKEN" => "the-token"},
      cli: "/opt/joseph/bin/joseph",
      instructions: "Be a worker."
    }

    %{dir: dir, session: session, context: context}
  end

  defp wait_for(fun, attempts \\ 50) do
    case fun.() do
      falsy when falsy in [nil, false] and attempts > 0 ->
        Process.sleep(50)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  defp read(dir, name) do
    wait_for(fn ->
      case File.read(Path.join(dir, name)) do
        {:ok, content} when content != "" -> content
        _ -> nil
      end
    end)
  end

  test "start launches claude with its session ID, MCP config, hooks and brief",
       %{dir: dir, session: session, context: context} do
    assert {:ok, native_id} = ClaudeCode.start(session, "Fix it.\nThen test it.", context)
    assert {:ok, _} = Ecto.UUID.cast(native_id)
    assert ClaudeCode.status(session) == :running

    args = read(dir, "args")
    assert args =~ "--session-id\n#{native_id}\n"
    assert args =~ "--append-system-prompt\nBe a worker.\n"
    assert args =~ "--permission-mode\nauto\n--extra\n--\nFix it.\nThen test it.\n"
    refute args =~ "--strict-mcp-config"

    assert read(dir, "env") =~ "JOSEPH_MCP_TOKEN=the-token"

    mcp = context.runtime_dir |> Path.join("mcp.json") |> File.read!() |> Jason.decode!()

    assert %{"command" => "/opt/joseph/bin/joseph", "args" => ["mcp"], "env" => env} =
             mcp["mcpServers"]["joseph"]

    assert env["JOSEPH_MCP_TOKEN"] == "the-token"

    settings =
      context.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

    assert [%{"hooks" => [%{"type" => "command", "command" => command}]}] =
             settings["hooks"]["Stop"]

    assert command == "'/opt/joseph/bin/joseph' signal turn_ended"

    assert Map.keys(settings["hooks"]) ==
             ~w(Notification PermissionRequest SessionStart Stop UserPromptSubmit)

    assert [%{"hooks" => [%{"command" => command, "timeout" => timeout}]}] =
             settings["hooks"]["PermissionRequest"]

    assert command == "'/opt/joseph/bin/joseph' permission"
    assert timeout > 60

    state = dir |> Path.join("claude.json") |> File.read!() |> Jason.decode!()
    assert state["projects"][dir]["hasTrustDialogAccepted"] == true
  end

  test "a coordinator gets no tools of Claude Code's own",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = ClaudeCode.start(session, nil, Map.put(context, :role, :coordinator))
    assert read(dir, "args") =~ "--tools\n\n--strict-mcp-config\n"
  end

  test "a state file that cannot be read stops the launch",
       %{dir: dir, session: session, context: context} do
    File.write!(Path.join(dir, "claude.json"), "not json")

    assert {:error, {:claude_config, _, _}} = ClaudeCode.start(session, nil, context)
    assert ClaudeCode.status(session) == :exited
    assert File.read!(Path.join(dir, "claude.json")) == "not json"
  end

  test "send types the input and submits it", %{dir: dir, session: session, context: context} do
    {:ok, _} = ClaudeCode.start(session, nil, context)
    read(dir, "args")

    assert :ok = ClaudeCode.send(session, "Use the main branch.")
    assert read(dir, "input") == "Use the main branch.\n"
  end

  test "resume passes the native session ID", %{dir: dir, session: session, context: context} do
    session = %{session | native_session_id: Ecto.UUID.generate()}

    assert :ok = ClaudeCode.resume(session, "carry on", context)
    assert read(dir, "args") =~ "--resume\n#{session.native_session_id}\n"

    assert {:error, :no_native_session_id} =
             ClaudeCode.resume(%{session | native_session_id: nil}, nil, context)
  end

  test "stop ends the tmux session, and a second stop is harmless",
       %{session: session, context: context} do
    {:ok, _} = ClaudeCode.start(session, nil, context)
    assert ClaudeCode.status(session) == :running

    assert :ok = ClaudeCode.stop(session)
    assert wait_for(fn -> ClaudeCode.status(session) == :exited end)
    assert :ok = ClaudeCode.stop(session)
  end

  test "sending to an agent that has gone is an error", %{session: session} do
    assert {:error, {:tmux, _}} = ClaudeCode.send(session, "anyone there?")
  end

  describe "interject/2" do
    defp start_showing(screen, %{dir: dir, session: session, context: context}) do
      File.write!(Path.join(dir, "screen"), screen)
      {:ok, _} = ClaudeCode.start(session, nil, context)
      read(dir, "args")
      assert wait_for(fn -> match?({:ok, text} when text != "", shown(session)) end)
    end

    defp shown(session) do
      with {:ok, text} <- Tmux.capture(session), do: {:ok, String.trim(text)}
    end

    test "types a message into the prompt of a working agent, whole", %{dir: dir} = context do
      start_showing(@working, context)

      assert :ok = ClaudeCode.interject(context.session, "One more thing.\n\nOn three lines.")
      assert read(dir, "input") == "One more thing.\n\nOn three lines.\n"
    end

    test "types nothing while a permission prompt is showing", %{dir: dir} = context do
      start_showing(@permission_prompt, context)

      assert {:hold, :dialog} = ClaudeCode.interject(context.session, "One more thing.")
      Process.sleep(500)
      assert File.read!(Path.join(dir, "input")) == ""
    end

    test "types nothing into a prompt that has text in it", %{dir: dir} = context do
      start_showing(String.replace(@working, "❯ ", "❯ half a thought"), context)

      assert {:hold, :draft} = ClaudeCode.interject(context.session, "One more thing.")
      Process.sleep(500)
      assert File.read!(Path.join(dir, "input")) == ""
    end

    test "is an error when the agent has gone", %{session: session} do
      assert {:error, {:tmux, _}} = ClaudeCode.interject(session, "anyone there?")
    end
  end

  test "says that it takes input in the middle of a turn" do
    assert Joseph.Harness.mid_turn_input?(ClaudeCode)
  end
end
