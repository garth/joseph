defmodule Joseph.Harness.ClaudeCodeTest do
  # Runs a stand-in for the claude command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{ClaudeCode, Tmux}
  alias Joseph.Sessions.Session

  # The files the tests read are moved into place whole, so that a test
  # never reads one that is half written.
  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args.part" && mv "$OUT/args.part" "$OUT/args"
  env | grep '^JOSEPH_\\|^CLAUDE_' > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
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
    # As Joseph.Paths.session_dir/2 makes it, whatever the umask is.
    File.mkdir_p!(Path.join(dir, "runtime"))
    File.chmod!(Path.join(dir, "runtime"), 0o700)

    command = Path.join(dir, "claude")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, ClaudeCode,
      command: command,
      args: ["--extra"],
      config_file: Path.join(dir, "claude.json"),
      managed_dir: Path.join(dir, "managed")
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
      instructions: "Be a worker.",
      connectors: {:ok, []}
    }

    %{dir: dir, session: session, context: context}
  end

  # Polls for up to ten seconds, which only a failing test waits out.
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

  # What the stand-in has been given to read. It arrives a line at a time,
  # and the last line only after the Enter, so the wait is for all of it.
  defp typed(dir, expected) do
    path = Path.join(dir, "input")
    wait_for(fn -> File.read(path) == {:ok, expected} end)
    File.read!(path)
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

    # The browser does the wheel's arithmetic, so Claude Code is not to
    # ramp the scrolling up on top of it.
    assert settings["wheelScrollAccelerationEnabled"] == false

    # The plan's usage is saved by a status line command, for the server
    # alone (Joseph.Usage.ClaudeCode).
    assert %{"type" => "command", "command" => status} = settings["statusLine"]
    assert status =~ Path.join(context.runtime_dir, "status-line.json")
    assert File.stat!(context.runtime_dir).mode |> Bitwise.band(0o777) == 0o700

    assert Map.keys(settings["hooks"]) ==
             ~w(Notification PermissionRequest PreToolUse SessionStart Stop StopFailure
                UserPromptSubmit)

    assert [%{"hooks" => [%{"command" => "'/opt/joseph/bin/joseph' signal turn_failed"}]}] =
             settings["hooks"]["StopFailure"]

    assert [%{"hooks" => [%{"command" => command, "timeout" => timeout}]}] =
             settings["hooks"]["PermissionRequest"]

    assert command == "'/opt/joseph/bin/joseph' permission"
    assert timeout > 60

    state = dir |> Path.join("claude.json") |> File.read!() |> Jason.decode!()
    assert state["projects"][dir]["hasTrustDialogAccepted"] == true
  end

  test "start takes instructions and a brief longer than tmux allows in a command",
       %{dir: dir, session: session, context: context} do
    instructions = String.duplicate("It's a long rule. ", 2_000)
    brief = String.duplicate("Do the 'next' thing. ", 2_000)

    assert {:ok, _} = ClaudeCode.start(session, brief, %{context | instructions: instructions})

    args = wait_for(fn -> (args = read(dir, "args")) && args =~ "\n--\n" && args end)
    assert args =~ "--append-system-prompt\n#{instructions}\n"
    assert args =~ "--\n#{brief}\n"
  end

  test "start and resume pass the session's model and effort",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = ClaudeCode.start(session, "Fix it.", context)
    args = read(dir, "args")
    refute args =~ "--model"
    refute args =~ "--effort"
    :ok = ClaudeCode.stop(session)
    File.rm!(Path.join(dir, "args"))

    session = %{session | model: "opus", effort: "high"}
    assert {:ok, native_id} = ClaudeCode.start(session, "Fix it.", context)
    assert read(dir, "args") =~ "--model\nopus\n--effort\nhigh\n--permission-mode\nauto\n"
    :ok = ClaudeCode.stop(session)
    File.rm!(Path.join(dir, "args"))

    assert :ok = ClaudeCode.resume(%{session | native_session_id: native_id}, "More.", context)
    args = read(dir, "args")
    assert args =~ "--resume\n#{native_id}\n"
    assert args =~ "--model\nopus\n--effort\nhigh\n"
  end

  test "in_use reads the effort from the hook and the model from the transcript",
       %{dir: dir, session: session} do
    transcript = Path.join(dir, "transcript.jsonl")

    lines = [
      %{type: "user", message: %{role: "user", content: "hi"}},
      %{type: "assistant", message: %{model: "claude-haiku-5-5", role: "assistant"}},
      %{type: "assistant", isSidechain: true, message: %{model: "claude-sonnet-5-5"}},
      %{type: "assistant", message: %{model: "claude-opus-5-5", role: "assistant"}},
      %{type: "assistant", message: %{model: "<synthetic>", role: "assistant"}},
      %{type: "last-prompt", lastPrompt: ~s(say "assistant")}
    ]

    File.write!(transcript, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")

    assert ClaudeCode.in_use(session, %{
             "transcript_path" => transcript,
             "effort" => %{"level" => "xhigh"}
           }) == %{model: "claude-opus-5-5", effort: "xhigh"}

    # Whatever cannot be read is left out.
    assert ClaudeCode.in_use(session, %{"transcript_path" => transcript}) ==
             %{model: "claude-opus-5-5"}

    assert ClaudeCode.in_use(session, %{"transcript_path" => Path.join(dir, "none.jsonl")}) == %{}
    assert ClaudeCode.in_use(session, %{"transcript_path" => Path.join(dir, "claude")}) == %{}
    assert ClaudeCode.in_use(session, %{"effort" => "high"}) == %{}

    # A session that has closed reads no transcript a hook names.
    for status <- ~w(completed failed cancelled archived) do
      assert ClaudeCode.in_use(%{session | status: status}, %{"transcript_path" => transcript}) ==
               %{}
    end
  end

  test "in_use finds the transcript by the session's ID and reads the effort of the last reply",
       %{dir: dir, session: session} do
    native_id = Ecto.UUID.generate()
    session = %{session | native_session_id: native_id}
    projects = Path.join(dir, "projects")
    File.mkdir_p!(Path.join(projects, "-some-cwd"))
    transcript = Path.join([projects, "-some-cwd", native_id <> ".jsonl"])

    Application.put_env(
      :joseph,
      ClaudeCode,
      Keyword.put(Application.get_env(:joseph, ClaudeCode), :projects_dir, projects)
    )

    write = fn lines ->
      File.write!(transcript, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")
    end

    # The shape Claude Code 2.1.331 writes: the model inside the message,
    # and the effort beside it.
    reply = fn model, extra ->
      Map.merge(%{type: "assistant", message: %{model: model, role: "assistant"}}, extra)
    end

    # No signal is needed, and no path from a hook.
    assert ClaudeCode.in_use(session, %{}) == %{}

    write.([reply.("claude-opus-5-5", %{effort: "high"})])
    assert ClaudeCode.in_use(session, %{}) == %{model: "claude-opus-5-5", effort: "high"}

    # The effort set for one turn is the one that reply was made with.
    write.([
      reply.("claude-opus-5-5", %{effort: "high"}),
      reply.("claude-fable-5-2", %{effort: "high", perTurnEffort: "max"})
    ])

    assert ClaudeCode.in_use(session, %{}) == %{model: "claude-fable-5-2", effort: "max"}

    # What the Stop hook says about the effort wins, and the path it gives
    # is not the one read.
    assert ClaudeCode.in_use(session, %{
             "transcript_path" => Path.join(dir, "elsewhere.jsonl"),
             "effort" => %{"level" => "low"}
           }) == %{model: "claude-fable-5-2", effort: "low"}

    # A reply with no effort beside it gives the model alone.
    write.([reply.("claude-haiku-5-5", %{})])
    assert ClaudeCode.in_use(session, %{}) == %{model: "claude-haiku-5-5"}
  end

  test "Joseph gets no tools of Claude Code's own",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = ClaudeCode.start(session, nil, Map.put(context, :role, :coordinator))
    args = read(dir, "args")
    assert args =~ "--tools\n\n--strict-mcp-config\n"
    # With no tools there is no dialog to keep from it.
    refute args =~ "--disallowedTools"

    settings =
      context.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

    refute Map.has_key?(settings["hooks"], "PreToolUse")
  end

  test "while memory is on, Joseph's agent has Claude Code's auto memory off and a worker keeps it",
       %{dir: dir, session: session, context: context} do
    coordinator = context |> Map.put(:role, :coordinator) |> Map.put(:memory, true)
    assert {:ok, _} = ClaudeCode.start(session, nil, coordinator)
    assert read(dir, "env") =~ "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1"
    Tmux.kill(session)
    File.rm(Path.join(dir, "env"))

    worker = context |> Map.put(:role, :worker) |> Map.put(:memory, true)
    assert {:ok, _} = ClaudeCode.start(session, "Fix it.", worker)
    refute read(dir, "env") =~ "CLAUDE_CODE_DISABLE_AUTO_MEMORY"
    Tmux.kill(session)
    File.rm(Path.join(dir, "env"))

    off = context |> Map.put(:role, :coordinator) |> Map.put(:memory, false)
    assert {:ok, _} = ClaudeCode.start(session, nil, off)
    refute read(dir, "env") =~ "CLAUDE_CODE_DISABLE_AUTO_MEMORY"
  end

  test "with a folder for the sign-in, every session is told where it is",
       %{dir: dir, session: session, context: context} do
    # A session outside the sandbox too: one that kept its sign-in
    # elsewhere would renew it there, and sign the others out.
    login = Path.join(dir, "login")
    Application.put_env(:joseph, :claude_login_dir, login)
    on_exit(fn -> Application.delete_env(:joseph, :claude_login_dir) end)

    assert {:ok, _} = ClaudeCode.start(session, "Fix it.", context)
    assert read(dir, "env") =~ "CLAUDE_SECURESTORAGE_CONFIG_DIR=#{login}\n"
    Tmux.kill(session)
    File.rm(Path.join(dir, "env"))

    assert {:ok, _} = ClaudeCode.start(session, nil, Map.put(context, :role, :coordinator))
    assert read(dir, "env") =~ "CLAUDE_SECURESTORAGE_CONFIG_DIR=#{login}\n"
  end

  test "a worker is launched without the tools that put up a dialog, and a call to one is refused",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = ClaudeCode.start(session, "Fix it.", Map.put(context, :role, :worker))

    assert read(dir, "args") =~
             "--disallowedTools\nAskUserQuestion,EnterPlanMode,ExitPlanMode\n"

    settings =
      context.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

    assert [%{"matcher" => matcher, "hooks" => [%{"type" => "command", "command" => command}]}] =
             settings["hooks"]["PreToolUse"]

    assert matcher == "AskUserQuestion|EnterPlanMode|ExitPlanMode"

    # The hook is a shell command, so it is run as Claude Code would run it.
    {printed, 0} = System.cmd("sh", ["-c", command])

    assert %{
             "hookSpecificOutput" => %{
               "hookEventName" => "PreToolUse",
               "permissionDecision" => "deny",
               "permissionDecisionReason" => reason
             }
           } = Jason.decode!(printed)

    assert reason =~ "request_input"
  end

  describe "the policy's connectors" do
    @connectors [
      %{server: "timesheet_example", label: "Timesheet", read: ["whoami"]},
      %{server: "tickets-example", label: "tickets-example", read: []}
    ]

    defp settings_file(context),
      do: context.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

    test "are a gate on every tool of theirs, at a start and at a resume",
         %{dir: dir, session: session, context: context} do
      context = Map.put(context, :connectors, {:ok, @connectors})
      assert {:ok, native_id} = ClaudeCode.start(session, "Fix it.", context)
      read(dir, "args")

      gated = fn ->
        settings = settings_file(context)

        # The dialog tools' hook stays, and the gate comes after it.
        assert [%{"matcher" => "AskUserQuestion" <> _}, gate] = settings["hooks"]["PreToolUse"]
        gated? = &Regex.match?(Regex.compile!(gate["matcher"]), &1)
        assert gated?.("mcp__timesheet_example__whoami")
        assert gated?.("mcp__tickets-example__close_ticket")
        refute gated?.("mcp__timesheet_examples__add")
        refute gated?.("mcp__other__mcp__timesheet_example__add")
        refute gated?.("mcp__joseph__complete_task")
        # A connector of the claude.ai account asks before it is listed.
        assert gated?.("mcp__claude_ai_New_One__send")

        # The server hears of the same tools' calls once they are made.
        for event <- ~w(PostToolUse PostToolUseFailure) do
          assert [%{"matcher" => matcher, "hooks" => [sent]}] = settings["hooks"][event]
          assert matcher == gate["matcher"]
          assert sent["command"] == "'/opt/joseph/bin/joseph' permission sent"
        end

        assert [hook] = gate["hooks"]
        assert hook["command"] == "'/opt/joseph/bin/joseph' permission gate"
        # A hook that fails or runs out of time must not let the call run,
        # and it is given longer than the server waits for a person.
        assert hook["onFailure"] == "block"
        assert hook["timeout"] > 24 * 60 * 60

        # A settings file in the task's folder cannot turn the gate off.
        assert settings["disableAllHooks"] == false
        refute Map.has_key?(settings, "permissions")
      end

      gated.()

      :ok = ClaudeCode.stop(session)
      File.rm!(Path.join(context.runtime_dir, "settings.json"))
      session = %{session | native_session_id: native_id}
      assert :ok = ClaudeCode.resume(session, "carry on", context)
      gated.()
    end

    test "leave the settings as they were when the policy names none",
         %{session: session, context: context} do
      assert {:ok, _} = ClaudeCode.start(session, nil, context)
      settings = settings_file(context)
      refute Map.has_key?(settings, "disableAllHooks")
      refute Map.has_key?(settings, "permissions")
      refute Map.has_key?(settings["hooks"], "PostToolUse")
      assert [%{"matcher" => "AskUserQuestion" <> _}] = settings["hooks"]["PreToolUse"]
    end

    test "stop the launch while the machine's settings switch the gate off",
         %{dir: dir, session: session, context: context} do
      managed = Path.join(dir, "managed")
      File.mkdir_p!(Path.join(managed, "managed-settings.d"))
      File.write!(Path.join(managed, "managed-settings.json"), ~s({"disableAllHooks": true}))
      gated = Map.put(context, :connectors, {:ok, @connectors})

      assert {:error, {:gate_off, [problem]}} = ClaudeCode.start(session, "Fix it.", gated)
      assert problem =~ "disableAllHooks"
      refute File.exists?(Path.join(context.runtime_dir, "settings.json"))

      # Without connectors there is no gate to switch off.
      assert {:ok, _native_id} = ClaudeCode.start(session, "Fix it.", context)
    end

    test "stop the launch when nobody knows which tools have to ask",
         %{dir: dir, session: session, context: context} do
      problem = {:invalid_policy, ["connectors must be a list"]}
      context = Map.put(context, :connectors, {:error, problem})

      assert {:error, ^problem} = ClaudeCode.start(session, "Fix it.", context)
      assert ClaudeCode.status(session) == :exited
      refute File.exists?(Path.join(dir, "args"))

      session = %{session | native_session_id: Ecto.UUID.generate()}
      assert {:error, ^problem} = ClaudeCode.resume(session, "carry on", context)
      refute File.exists?(Path.join(context.runtime_dir, "settings.json"))
    end

    test "are not asked of Joseph's own agent, which has no MCP server but the server's",
         %{session: session, context: context} do
      context =
        context
        |> Map.put(:role, :coordinator)
        |> Map.put(:connectors, {:error, {:invalid_policy, ["connectors must be a list"]}})

      assert {:ok, _native_id} = ClaudeCode.start(session, nil, context)
      settings = settings_file(context)
      refute Map.has_key?(settings["hooks"], "PreToolUse")
      refute Map.has_key?(settings, "disableAllHooks")
    end
  end

  test "turn_failure reads the error from the StopFailure hook", %{session: session} do
    assert ClaudeCode.turn_failure(session, %{
             "hook_event_name" => "StopFailure",
             "error" => "rate_limit",
             "error_details" => "429 Too Many Requests",
             "last_assistant_message" => "API Error: Rate limit reached"
           }) == %{
             error: "rate_limit",
             message: "API Error: Rate limit reached\n429 Too Many Requests"
           }

    assert ClaudeCode.turn_failure(session, %{}) == %{error: nil, message: ""}
  end

  test "waiting_at picks out the notifications that mean Claude Code waits for a person",
       %{session: session} do
    assert ClaudeCode.waiting_at(session, %{
             "notification_type" => "permission_prompt",
             "message" => "Claude needs your permission to use Bash"
           }) == %{kind: "permission_prompt", message: "Claude needs your permission to use Bash"}

    assert %{kind: "elicitation_dialog", message: "Form: Pick one"} =
             ClaudeCode.waiting_at(session, %{
               "notification_type" => "elicitation_dialog",
               "title" => "Form",
               "message" => "Pick one"
             })

    assert ClaudeCode.waiting_at(session, %{"notification_type" => "idle_prompt"}) == nil
    assert ClaudeCode.waiting_at(session, %{"notification_type" => "auth_success"}) == nil
    assert ClaudeCode.waiting_at(session, %{"message" => "no type"}) == nil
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
    assert typed(dir, "Use the main branch.\n") == "Use the main branch.\n"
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

  test "last_output says when the terminal last showed anything new",
       %{dir: dir, session: session, context: context} do
    assert ClaudeCode.last_output(session) == nil

    {:ok, _} = ClaudeCode.start(session, nil, context)
    read(dir, "args")
    assert %DateTime{} = first = wait_for(fn -> ClaudeCode.last_output(session) end)
    assert abs(DateTime.diff(DateTime.utc_now(), first)) < 10

    # tmux keeps the time in whole seconds.
    Process.sleep(1_100)
    assert ClaudeCode.last_output(session) == first

    assert :ok = ClaudeCode.send(session, "hello")
    assert wait_for(fn -> DateTime.compare(ClaudeCode.last_output(session), first) == :gt end)
  end

  test "last_message is the text the Stop hook gives", %{session: session} do
    assert ClaudeCode.last_message(session, %{"last_assistant_message" => "Which one?"}) ==
             "Which one?"

    assert ClaudeCode.last_message(session, %{"transcript_path" => "/nowhere.jsonl"}) == nil
  end

  test "sending to an agent that has gone is an error", %{session: session} do
    assert {:error, {:tmux, _}} = ClaudeCode.send(session, "anyone there?")
  end

  describe "interject/2" do
    defp start_showing(screen, %{dir: dir, session: session, context: context}) do
      File.write!(Path.join(dir, "screen"), screen)
      {:ok, _} = ClaudeCode.start(session, nil, context)
      read(dir, "args")
      # The whole screen, down to its last line, with the stand-in reading.
      last = screen |> String.trim() |> String.split("\n") |> List.last() |> String.trim()

      assert wait_for(fn ->
               match?({:ok, text} when text != "", shown(session)) and
                 String.ends_with?(elem(shown(session), 1), last)
             end)

      assert wait_for(fn -> File.exists?(Path.join(dir, "input")) end)
    end

    defp shown(session) do
      with {:ok, text} <- Tmux.capture(session), do: {:ok, String.trim(text)}
    end

    test "types a message into the prompt of a working agent, whole", %{dir: dir} = context do
      start_showing(@working, context)

      assert :ok = ClaudeCode.interject(context.session, "One more thing.\n\nOn three lines.")
      whole = "One more thing.\n\nOn three lines.\n"
      assert typed(dir, whole) == whole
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

  describe "screen/1" do
    test "gives what the terminal shows, and says a prompt is a prompt", context do
      start_showing(@working, context)

      assert {:ok, %{state: "prompt", text: text}} = ClaudeCode.screen(context.session)
      assert text =~ "● Running the tests"
      assert text =~ "auto mode on"
      refute text =~ ~r/ \n/
      refute String.ends_with?(text, "\n")
    end

    test "says a permission prompt is a dialog, and shows it", context do
      start_showing(@permission_prompt, context)

      assert {:ok, %{state: "dialog", text: text}} = ClaudeCode.screen(context.session)
      assert text =~ "Do you want to create outside.txt?"
    end

    test "is gone when the agent has", %{session: session} do
      assert {:error, :gone} = ClaudeCode.screen(session)
    end
  end

  describe "screen_tail/1" do
    test "gives the screen, without its empty lines", context do
      start_showing(@permission_prompt, context)

      tail = wait_for(fn -> ClaudeCode.screen_tail(context.session) end)
      assert tail =~ " Do you want to create outside.txt?\n ❯ 1. Yes\n   2. No\n"
      refute tail =~ "\n\n"
    end

    test "is nothing when the agent has gone", %{session: session} do
      assert ClaudeCode.screen_tail(session) == nil
    end

    # Review of PR #172, finding 7: the adapter cut the screen to its last
    # 40 lines, so the masking never saw a key's first line above the cut.
    test "gives the whole screen, which the server masks before it cuts", context do
      body = for n <- 1..44, do: Base.encode64(:crypto.strong_rand_bytes(48)) <> "#{rem(n, 10)}"

      screen =
        Enum.join(
          ["$ cat id_rsa", "-----BEGIN RSA PRIVATE KEY-----"] ++
            body ++ ["-----END RSA PRIVATE KEY-----", "$ "],
          "\n"
        )

      start_showing(screen, context)

      assert wait_for(fn ->
               ClaudeCode.screen_tail(context.session) =~ "BEGIN RSA PRIVATE KEY"
             end)

      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "real-claude", ClaudeCode))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      tail = Joseph.Harness.screen_tail(%{context.session | harness: "real-claude"})
      assert tail =~ "[private key redacted]"
      for line <- body, do: refute(tail =~ line)
      assert length(String.split(tail, "\n")) <= 40
    end

    # Second review of PR #241, N7: the pane is 200 columns wide, and a
    # token longer than that came out as two lines, its second half with
    # nothing to say it was a secret.
    test "gives a line the pane wrapped whole, for the masking", context do
      token = for(_ <- 1..30, into: "", do: Base.encode16(:crypto.strong_rand_bytes(5)))
      start_showing("$ env\nAPI_TOKEN=#{token}\n$ ", context)

      assert wait_for(fn -> ClaudeCode.screen_tail(context.session) =~ "API_TOKEN" end)
      assert ClaudeCode.screen_tail(context.session) =~ "API_TOKEN=#{token}"
      assert {:ok, %{text: text}} = ClaudeCode.screen(context.session)
      assert text =~ "API_TOKEN=#{token}"

      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "real-claude", ClaudeCode))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      tail = Joseph.Harness.screen_tail(%{context.session | harness: "real-claude"})
      assert tail =~ "API_TOKEN="
      refute tail =~ binary_part(token, 240, 60)
    end
  end

  test "says that it takes input in the middle of a turn" do
    assert Joseph.Harness.mid_turn_input?(ClaudeCode)
  end
end
