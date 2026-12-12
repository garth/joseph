defmodule Joseph.Harness.CopilotTest do
  # Runs a stand-in for the copilot command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{Copilot, Tmux}
  alias Joseph.Sessions.Session

  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args.part" && mv "$OUT/args.part" "$OUT/args"
  env | grep -E '^(JOSEPH_|COPILOT_)' > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  exec cat > "$OUT/input"
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-copilot-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "cwd"))
    File.mkdir_p!(Path.join(dir, "runtime"))
    File.mkdir_p!(Path.join(dir, "files"))

    command = Path.join(dir, "copilot")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, Copilot,
      command: command,
      args: ["--extra"],
      home: dir,
      models: ["gpt-5.6-luna", "claude-sonnet-5.5"],
      efforts: ~w(low medium high)
    )

    session = %Session{id: Ecto.UUID.generate(), status: "starting"}

    on_exit(fn ->
      Application.delete_env(:joseph, Copilot)
      Tmux.kill(session)
      File.rm_rf!(dir)
    end)

    context = %{
      cwd: Path.join(dir, "cwd"),
      trust_dir: dir,
      runtime_dir: Path.join(dir, "runtime"),
      env: %{
        "OUT" => dir,
        "JOSEPH_MCP_TOKEN" => "the-token",
        "JOSEPH_FILES_DIR" => Path.join(dir, "files")
      },
      cli: "/opt/joseph/bin/joseph",
      instructions: "Be a \"worker\".\nReport back.",
      role: :worker
    }

    %{dir: dir, session: session, context: context}
  end

  defp wait_for(fun, attempts \\ 200) do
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

  defp json(path), do: path |> File.read!() |> Jason.decode!()

  test "start launches copilot with the joseph MCP server, hooks, instructions and brief",
       %{dir: dir, session: session, context: context} do
    assert {:ok, native_id} = Copilot.start(session, "Fix it.\nThen test it.", context)
    assert {:ok, ^native_id} = Ecto.UUID.cast(native_id)
    assert Copilot.status(session) == :running

    args = read(dir, "args")
    runtime = context.runtime_dir
    assert args =~ ~r/\A--session-id\n#{native_id}\n--no-auto-update\n/
    assert args =~ "--plugin-dir\n#{runtime}/plugin\n"
    assert args =~ "--additional-mcp-config\n@#{runtime}/mcp.json\n"
    assert args =~ "--no-ask-user\n"
    assert args =~ "--allow-all-tools\n--allow-all-urls\n"
    assert args =~ "--add-dir\n#{Path.join(dir, "files")}\n"
    refute args =~ "--available-tools"
    refute args =~ "--model"
    # A worker's brief is followed by the rule on how to report.
    assert args =~ "--extra\n--interactive=Fix it.\nThen test it.\n\n---\nFrom the Joseph server:"
    assert args =~ "joseph-complete_task"

    # The token reaches the agent's environment and the MCP file, which only
    # the owner may read, but is not on the command line.
    env = read(dir, "env")
    assert env =~ "JOSEPH_MCP_TOKEN=the-token"
    assert env =~ "COPILOT_CUSTOM_INSTRUCTIONS_DIRS=#{runtime}/instructions"
    refute args =~ "the-token"

    mcp = json(Path.join(runtime, "mcp.json"))

    assert mcp["mcpServers"]["joseph"] == %{
             "type" => "local",
             "command" => "/opt/joseph/bin/joseph",
             "args" => ["mcp"],
             "env" => context.env,
             "tools" => ["*"]
           }

    assert %File.Stat{mode: mode} = File.stat!(Path.join(runtime, "mcp.json"))
    assert Bitwise.band(mode, 0o077) == 0

    # Copilot reads the instructions from a file ending .instructions.md.
    assert File.read!(Path.join([runtime, "instructions", "joseph.instructions.md"])) =~
             "Be a \"worker\".\nReport back."

    plugin = json(Path.join([runtime, "plugin", ".plugin", "plugin.json"]))
    assert plugin["name"] == "joseph"
    assert plugin["hooks"] == "hooks/hooks.json"

    hooks = json(Path.join([runtime, "plugin", "hooks", "hooks.json"]))["hooks"]
    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal ready"}] = hooks["sessionStart"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal turn_started"}] =
             hooks["userPromptSubmitted"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal turn_ended"}] = hooks["agentStop"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' permission copilot", "timeoutSec" => wait}] =
             hooks["notification"]

    assert wait > 3600
    # No permissionRequest hook: Copilot runs it for every tool call.
    refute Map.has_key?(hooks, "permissionRequest")
    assert [%{"bash" => "sh '" <> _}] = hooks["errorOccurred"]

    # The script for a failed request passes on only a failed model call.
    script = File.read!(Path.join(runtime, "model-failed.sh"))
    assert script =~ ~s(*'"errorContext":"model_call"'*)
    assert script =~ "'/opt/joseph/bin/joseph' signal model_failed"

    # Force pushes are refused: by Copilot's own rules for a flag straight
    # after `git push`, and by a hook for one anywhere after it.
    assert args =~ "--deny-tool\nshell(git push --force:*)\n"
    assert args =~ "--deny-tool\nshell(git push -f:*)\n"
    assert [%{"bash" => "sh '" <> _}] = hooks["preToolUse"]
    assert File.read!(Path.join(runtime, "force-push.sh")) == Copilot.force_push_script()

    # The working directory, which is in none of the server's locations
    # here, is trusted in Copilot's state file.
    assert json(Path.join(dir, "config.json"))["trustedFolders"] == [context.cwd]
  end

  test "Joseph's own agent has only the server's tools",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = Copilot.start(session, "Hello.", %{context | role: :coordinator})

    args = read(dir, "args")
    assert args =~ "--available-tools\njoseph\n--allow-all-tools\n--disable-builtin-mcps\n"
    # Joseph has no shell to push with.
    refute args =~ "--deny-tool"
    hooks = json(Path.join([context.runtime_dir, "plugin", "hooks", "hooks.json"]))["hooks"]
    refute Map.has_key?(hooks, "preToolUse")
    assert String.ends_with?(args, "--interactive=Hello.\n")
    refute args =~ "--add-dir"
    refute args =~ "From the Joseph server"
  end

  test "the permissions setting decides how a worker runs",
       %{dir: dir, session: session, context: context} do
    config = Application.get_env(:joseph, Copilot)

    for {setting, expected, unexpected} <- [
          {"allow-all", "--allow-all\n", "--allow-all-tools"},
          {"ask", "--allow-tool\njoseph\n", "--allow-all"}
        ] do
      Application.put_env(:joseph, Copilot, Keyword.put(config, :permissions, setting))
      File.rm(Path.join(dir, "args"))
      assert {:ok, _} = Copilot.start(session, nil, context)
      args = read(dir, "args")
      assert args =~ expected
      refute args =~ unexpected
      # Force pushes are refused whatever the mode.
      assert args =~ "--deny-tool\nshell(git push -f:*)\n"
      :ok = Copilot.stop(session)
      wait_for(fn -> not Tmux.alive?(session) end)
    end
  end

  test "the block on force pushes can be turned off",
       %{dir: dir, session: session, context: context} do
    config = Application.get_env(:joseph, Copilot)
    Application.put_env(:joseph, Copilot, Keyword.put(config, :block_force_push, false))

    assert {:ok, _} = Copilot.start(session, nil, context)
    args = read(dir, "args")
    refute args =~ "--deny-tool"
    hooks = json(Path.join([context.runtime_dir, "plugin", "hooks", "hooks.json"]))["hooks"]
    refute Map.has_key?(hooks, "preToolUse")
  end

  test "start and resume pass the model and effort; resume takes the session ID",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "gpt-5.6-luna", effort: "high"}
    assert {:ok, native_id} = Copilot.start(session, "Fix it.", context)
    args = read(dir, "args")
    assert args =~ "--model\ngpt-5.6-luna\n--reasoning-effort\nhigh\n"
    :ok = Copilot.stop(session)
    File.rm!(Path.join(dir, "args"))

    assert {:error, :no_native_session_id} =
             Copilot.resume(%{session | native_session_id: "not-a-uuid"}, "More.", context)

    assert :ok = Copilot.resume(%{session | native_session_id: native_id}, "More.", context)
    args = read(dir, "args")
    assert args =~ ~r/\A--resume\n#{native_id}\n--no-auto-update\n/
    assert args =~ "--model\ngpt-5.6-luna\n"
    # A later message gets no footer: only the brief does.
    assert String.ends_with?(args, "--interactive=More.\n")
  end

  test "send types a message in and presses Enter", %{
    dir: dir,
    session: session,
    context: context
  } do
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")
    assert :ok = Copilot.send(session, "Next step.")
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "Next step.\n"} end)
  end

  test "a dialog on the screen is what the agent waits at",
       %{dir: dir, session: session, context: context} do
    File.cp!("test/support/fixtures/copilot/trust.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")

    assert %{kind: "trust_prompt", message: "Confirm folder trust: Do you trust" <> _} =
             wait_for(fn -> Copilot.screen_waiting(session) end)

    assert {:hold, :dialog} = Copilot.interject(session, "Also this.")
  end

  test "an approved permission prompt is answered with Enter, only while it is on the screen",
       %{dir: dir, session: session, context: context} do
    File.cp!("test/support/fixtures/copilot/path.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")
    wait_for(fn -> Copilot.screen_waiting(session) end)

    other = %{"tool_input" => %{"message" => "Path permission needed: /etc/passwd"}}

    assert {:error, :no_prompt} =
             Copilot.answer_prompt(session, other, %{"behavior" => "allow"})

    request = %{"tool_input" => %{"message" => "Path permission needed: /etc/hostname"}}
    assert :ok = Copilot.answer_prompt(session, request, %{"behavior" => "allow"})
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "\n"} end)
  end

  test "an agent whose terminal has gone waits at nothing and answers nothing",
       %{session: session} do
    assert Copilot.screen_waiting(session) == nil

    assert {:error, _} =
             Copilot.answer_prompt(session, %{"tool_input" => %{"message" => "x: y"}}, %{
               "behavior" => "allow"
             })
  end

  test "a notification of a prompt is what the agent waits at" do
    data = %{
      "notification_type" => "permission_prompt",
      "title" => "Permission needed",
      "message" => "Path permission needed: /etc/hostname"
    }

    assert Copilot.waiting_at(%Session{}, data) == %{
             kind: "permission_prompt",
             message: "Permission needed: Path permission needed: /etc/hostname"
           }

    assert Copilot.waiting_at(%Session{}, %{"notification_type" => "agent_idle"}) == nil
  end

  test "the models and efforts are the configured ones" do
    assert Copilot.options() == %{
             models: ["gpt-5.6-luna", "claude-sonnet-5.5"],
             efforts: ~w(low medium high)
           }
  end
end
