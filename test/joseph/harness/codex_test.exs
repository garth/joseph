defmodule Joseph.Harness.CodexTest do
  # Runs a stand-in for the codex command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{Codex, Tmux}
  alias Joseph.Sessions.Session

  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args.part" && mv "$OUT/args.part" "$OUT/args"
  env | grep '^JOSEPH_' > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  exec cat > "$OUT/input"
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-codex-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "cwd"))
    File.mkdir_p!(Path.join(dir, "runtime"))
    File.mkdir_p!(Path.join(dir, "files"))

    command = Path.join(dir, "codex")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, Codex, command: command, args: ["--extra"], home: dir)

    session = %Session{id: Ecto.UUID.generate(), status: "starting"}

    on_exit(fn ->
      Application.delete_env(:joseph, Codex)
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

  # The value of each `-c` override, by key.
  defp overrides(args) do
    args
    |> String.split("\n")
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      ["-c", pair] ->
        [key, value] = String.split(pair, "=", parts: 2)
        [{key, value}]

      _ ->
        []
    end)
    |> Map.new()
  end

  test "start launches codex with the joseph MCP server, hooks, instructions and brief",
       %{dir: dir, session: session, context: context} do
    assert {:ok, "pending-" <> provisional} =
             Codex.start(session, "Fix it.\nThen test it.", context)

    assert {:ok, _} = Ecto.UUID.cast(provisional)
    assert Codex.status(session) == :running

    args = read(dir, "args")
    assert args =~ ~r/\A--no-daemon\n--dangerously-bypass-hook-trust\n--cd\n#{context.cwd}\n/
    assert args =~ "--sandbox\nworkspace-write\n--ask-for-approval\non-request\n"
    assert args =~ "--add-dir\n#{Path.join(dir, "files")}\n"
    # A worker's brief is followed by the rule on how to report.
    assert args =~ "--extra\n--\nFix it.\nThen test it.\n\n---\nFrom the Joseph server:"
    assert args =~ "tools.mcp__joseph__complete_task"
    refute args =~ "--model"

    # The token reaches the agent's environment, and so its MCP server and
    # hooks, but is not on the command line.
    assert read(dir, "env") =~ "JOSEPH_MCP_TOKEN=the-token"
    refute args =~ "the-token"

    config = overrides(args)
    assert config["developer_instructions"] == ~s("Be a \\"worker\\".\\nReport back.")
    assert config["approvals_reviewer"] == ~s("auto_review")
    assert config["sandbox_workspace_write.network_access"] == "true"
    assert config["check_for_update_on_startup"] == "false"
    refute Map.has_key?(config, "model_reasoning_effort")

    assert config["mcp_servers.joseph"] ==
             ~s({args = ["mcp"], command = "/opt/joseph/bin/joseph", ) <>
               ~s(default_tools_approval_mode = "approve", ) <>
               ~s(env_vars = ["JOSEPH_FILES_DIR", "JOSEPH_MCP_TOKEN", "OUT"], ) <>
               ~s(startup_timeout_sec = 30, tool_timeout_sec = 600})

    assert config["hooks.Stop"] ==
             ~s([{hooks = [{command = "'/opt/joseph/bin/joseph' signal turn_ended", ) <>
               ~s(type = "command"}]}])

    assert config["hooks.SessionStart"] =~ "signal ready"
    assert config["hooks.UserPromptSubmit"] =~ "signal turn_started"
    assert config["hooks.PreCompact"] =~ "signal compacting"
    assert config["hooks.PostCompact"] =~ "signal compacted"
    assert config["hooks.PermissionRequest"] =~ "'/opt/joseph/bin/joseph' permission"
    assert config["hooks.PostModelRequest"] =~ "async = true"
    # The working directory is trusted, and nothing else: not the folder
    # the harness context names for trust, which for a worktree is the
    # repository it belongs to.
    assert config["projects"] == ~s({"#{context.cwd}" = {trust_level = "trusted"}})
    refute Enum.any?(Map.keys(config), &String.starts_with?(&1, "projects."))
    refute config["projects"] =~ ~s("#{dir}")

    # The script for a failed request passes on only a failed one.
    script = File.read!(Path.join(context.runtime_dir, "model-failed.sh"))
    assert script =~ ~s(*'"status":"failed"'*)
    assert script =~ "'/opt/joseph/bin/joseph' signal model_failed"
  end

  test "Joseph's own agent can run nothing and has only the server's tools",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = Codex.start(session, "Hello.", %{context | role: :coordinator})

    args = read(dir, "args")
    assert args =~ "--sandbox\nread-only\n--ask-for-approval\nnever\n"
    assert String.ends_with?(args, "--\nHello.\n")
    refute args =~ "--add-dir"

    config = overrides(args)
    assert config["web_search"] == ~s("disabled")
    assert config["features.shell_tool"] == "false"
    assert config["features.unified_exec"] == "false"
    assert config["features.multi_agent"] == "false"
    # Joseph's memory is the server's, so Codex keeps none of its own.
    assert config["features.memories"] == "false"
    refute Map.has_key?(config, "approvals_reviewer")
    assert config["mcp_servers.joseph"] =~ ~s(command = "/opt/joseph/bin/joseph")
  end

  test "start and resume pass the model and effort; resume takes Codex's own ID",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "gpt-5.6-luna", effort: "high"}
    assert {:ok, provisional} = Codex.start(session, "Fix it.", context)
    args = read(dir, "args")
    assert args =~ "--model\ngpt-5.6-luna\n"
    assert overrides(args)["model_reasoning_effort"] == ~s("high")
    :ok = Codex.stop(session)
    File.rm!(Path.join(dir, "args"))

    # Before Codex has said what its thread is called, there is nothing to resume.
    assert {:error, :no_native_session_id} =
             Codex.resume(%{session | native_session_id: provisional}, "More.", context)

    thread = "01a2636d-66c4-78a1-99e3-0319278bf627"
    assert :ok = Codex.resume(%{session | native_session_id: thread}, "More.", context)
    args = read(dir, "args")
    assert args =~ ~r/\Aresume\n#{thread}\n--no-daemon\n/
    assert args =~ "--model\ngpt-5.6-luna\n"
    assert args =~ "--\nMore.\n"
  end

  test "send types a message in and presses Enter", %{
    dir: dir,
    session: session,
    context: context
  } do
    assert {:ok, _} = Codex.start(session, nil, context)
    read(dir, "args")
    assert :ok = Codex.send(session, "Next step.")
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "Next step.\n"} end)
  end

  test "compact types /compact alone at the empty prompt",
       %{dir: dir, session: session, context: context} do
    File.cp!("test/support/fixtures/codex/idle.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Codex.start(session, nil, context)
    read(dir, "args")
    wait_for(fn -> Codex.screen_tail(session) =~ "Ask Codex" end)

    assert :ok = Codex.compact(session, "Keep the open questions.")
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "/compact\n"} end)
  end

  # A stand-in that reads its terminal raw, so a control key reaches it
  # as the byte it is.
  @raw_stand_in """
  #!/bin/sh
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  stty raw -echo
  exec cat > "$OUT/input"
  """

  defp start_with_draft(dir, session, context, draft) do
    File.write!(Path.join(dir, "codex"), @raw_stand_in)

    screen =
      "test/support/fixtures/codex/idle.screen"
      |> File.read!()
      |> String.replace("\e[2mAsk Codex to do anything\e[0m", draft)

    File.write!(Path.join(dir, "screen"), screen)
    assert {:ok, _} = Codex.start(session, nil, context)
    wait_for(fn -> Codex.screen_tail(session) =~ draft end)
    # The stand-in has its terminal raw once the input file is there.
    wait_for(fn -> File.exists?(Path.join(dir, "input")) end)
  end

  # Second review: pressing Enter on a draft that read `/compact` sent a
  # draft someone else had typed, and a retry after Codex turned the
  # command down could send the next message after it.
  test "compact types nothing into a prompt that holds a draft",
       %{dir: dir, session: session, context: context} do
    start_with_draft(dir, session, context, "/compact")

    assert {:error, {:not_at_prompt, :draft}} = Codex.compact(session, nil)
    Process.sleep(300)
    assert File.read!(Path.join(dir, "input")) == ""
  end

  # Codex leaves a `/compact` it turned down in its prompt.
  test "withdraw_compact clears a /compact left in the prompt",
       %{dir: dir, session: session, context: context} do
    start_with_draft(dir, session, context, "/compact")

    assert :ok = Codex.withdraw_compact(session)
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "\x15"} end)
  end

  test "withdraw_compact leaves any other draft alone",
       %{dir: dir, session: session, context: context} do
    start_with_draft(dir, session, context, "/compact please")

    assert :ok = Codex.withdraw_compact(session)
    Process.sleep(300)
    assert File.read!(Path.join(dir, "input")) == ""
  end

  test "a dialog on the screen is what the agent waits at",
       %{dir: dir, session: session, context: context} do
    File.cp!("test/support/fixtures/codex/trust.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Codex.start(session, nil, context)
    read(dir, "args")

    assert %{kind: "trust_prompt", message: "Trust this folder?" <> _} =
             wait_for(fn -> Codex.screen_waiting(session) end)
  end

  test "an agent whose terminal has gone waits at nothing", %{session: session} do
    assert Codex.screen_waiting(session) == nil
  end

  test "a message is held back from a screen that is not the empty prompt",
       %{dir: dir, session: session, context: context} do
    File.write!(Path.join(dir, "screen"), "Would you like to run the following command?\n")
    assert {:ok, _} = Codex.start(session, nil, context)
    read(dir, "args")

    assert wait_for(fn -> Codex.screen_tail(session) =~ "Would you like" end)
    assert {:hold, :dialog} = Codex.interject(session, "Also this.")
    assert {:ok, %{state: "dialog", text: text}} = Codex.screen(session)
    assert text =~ "Would you like to run"
  end
end
