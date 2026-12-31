defmodule Joseph.Harness.OpenCodeTest do
  # Runs a stand-in for the opencode command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{Copilot, OpenCode, Tmux}
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args.part" && mv "$OUT/args.part" "$OUT/args"
  env | grep -E '^(JOSEPH_|OPENCODE_|GIT_CONFIG_)' > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
  printf '%s' "$OPENCODE_CONFIG_CONTENT" > "$OUT/config.json"
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  exec cat > "$OUT/input"
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-opencode-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "cwd"))

    command = Path.join(dir, "opencode")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, OpenCode,
      command: command,
      args: ["--extra"],
      models: ["anthropic/claude-sonnet-5", "github-copilot/claude-haiku-5.5"],
      efforts: ~w(low high)
    )

    session = %Session{id: Ecto.UUID.generate(), status: "starting"}

    on_exit(fn ->
      Application.delete_env(:joseph, OpenCode)
      Tmux.kill(session)
      File.rm_rf!(dir)
      File.rm_rf!(Paths.session_dir(:runtime, session.id))
    end)

    context = %{
      cwd: Path.join(dir, "cwd"),
      # Where `send/3` looks for the launch's first message.
      runtime_dir: Paths.session_dir(:runtime, session.id),
      env: %{"OUT" => dir, "JOSEPH_MCP_TOKEN" => "the-token"},
      cli: "/opt/joseph/bin/joseph",
      instructions: "Be a \"worker\".\nReport back.",
      role: :worker
    }

    %{dir: dir, session: session, context: context}
  end

  # A screen the stand-in draws as OpenCode would: its rows fill the pane
  # (50 rows high, as `Tmux` starts it) down to the bottom, and the cursor
  # stays on the last one.
  defp put_screen(dir, name) do
    rows =
      "test/support/fixtures/open_code/#{name}.screen"
      |> File.read!()
      |> String.trim_trailing("\n")
      |> String.split("\n")

    screen = String.duplicate("\n", 50 - length(rows)) <> Enum.join(rows, "\n")
    File.write!(Path.join(dir, "screen"), screen)
  end

  # Whether the stand-in has drawn its screen down to the pane's bottom.
  defp drawn?(session) do
    case Tmux.capture(session) do
      {:ok, screen} -> String.contains?(screen, "oc/proj")
      _ -> false
    end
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

  # What the server wrote in the plugin for this launch.
  defp constants(context) do
    source = File.read!(Path.join([context.runtime_dir, "plugin", "index.js"]))
    [_, json] = Regex.run(~r/^const JOSEPH = (.*)$/m, source)
    Jason.decode!(json)
  end

  # The first message of this launch, which the plugin sends.
  defp first_message(context), do: File.read!(Path.join(context.runtime_dir, "first-message"))

  # What the plugin, which the stand-in does not run, does in the end.
  defp plugin_done(context), do: File.rm!(Path.join(context.runtime_dir, "first-message"))

  defp config(dir) do
    # The stand-in writes its arguments first and this after them.
    wait_for(fn ->
      with {:ok, text} <- File.read(Path.join(dir, "config.json")),
           {:ok, config} <- Jason.decode(text),
           do: config,
           else: (_ -> nil)
    end)
  end

  test "start launches opencode with the joseph MCP server, plugin and instructions, and the brief in the plugin",
       %{dir: dir, session: session, context: context} do
    assert {:ok, native_id} = OpenCode.start(session, "Fix it.\nThen test it.", context)
    assert native_id == "ses_joseph_" <> session.id
    assert OpenCode.status(session) == :running

    args = read(dir, "args")
    runtime = context.runtime_dir
    assert args == "--standalone\n--session\n#{native_id}\n--auto\n--extra\n"

    # The plugin sends the brief. A worker's is followed by the rule on how
    # to report.
    first = Path.join(runtime, "first-message")
    assert %{"first" => ^first, "resumed" => false} = constants(context)
    assert Bitwise.band(File.stat!(first).mode, 0o777) == 0o600
    brief = first_message(context)
    assert brief =~ "Fix it.\nThen test it.\n\n---\nFrom the Joseph server:"
    assert brief =~ "joseph_complete_task"

    env = read(dir, "env")
    assert env =~ "JOSEPH_MCP_TOKEN=the-token"

    config = config(dir)

    assert config["mcp"]["servers"]["joseph"] == %{
             "type" => "local",
             "command" => ["/opt/joseph/bin/joseph", "mcp"],
             "pool" => false,
             "codemode" => false
           }

    assert config["plugins"] == [Path.join(runtime, "plugin")]
    refute Map.has_key?(config, "model")
    refute Jason.encode!(config) =~ "the-token"

    assert %{"action" => "question", "effect" => "deny"} =
             Enum.find(config["permissions"], &(&1["action"] == "question"))

    assert File.read!(Path.join(runtime, "instructions.md")) == context.instructions

    plugin = File.read!(Path.join([runtime, "plugin", "index.js"]))
    assert plugin =~ ~s("session":"#{native_id}")
    assert plugin =~ ~s("cli":"/opt/joseph/bin/joseph")
    assert plugin =~ ~s("relay":false)
    assert plugin =~ ~s("force_push_script":"#{runtime}/force-push.sh")
    refute plugin =~ "__JOSEPH__"

    screen = File.read!(Path.join([runtime, "plugin", "tui.js"]))
    assert screen =~ ~s(const sessionID = "#{native_id}")
    refute screen =~ "__SESSION__"

    for name <- ~w(index.js tui.js) do
      mode = File.stat!(Path.join([runtime, "plugin", name])).mode
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    # The worker's git uses Joseph's hooks, which refuse forced updates.
    assert env =~ ~r/^GIT_CONFIG_KEY_\d+=core.hooksPath$/m
    assert File.read!(Path.join([runtime, "git-hooks", "pre-push"])) == Copilot.git_hook_script()
    assert File.read!(Path.join(runtime, "force-push.sh")) == Copilot.force_push_script()
  end

  # What OpenCode makes of these is in open_code/personal_files_test.exs.
  test "a worker, new or resumed, is given the text of the project's rules and its skills",
       %{dir: dir, session: session, context: context} do
    File.write!(Path.join(context.cwd, "CLAUDE.md"), "Ours.")
    File.mkdir_p!(Path.join(context.cwd, ".claude/skills"))

    assert {:ok, native_id} = OpenCode.start(session, "Fix it.", context)
    assert_project_files(dir, context, "Ours.")

    :ok = OpenCode.stop(session)
    for name <- ~w(args env config.json), do: File.rm!(Path.join(dir, name))
    File.write!(Path.join(context.cwd, "CLAUDE.md"), "Ours, changed.")

    session = %{session | native_session_id: native_id}
    assert :ok = OpenCode.resume(session, "More.", context)
    assert_project_files(dir, context, "Ours, changed.")

    # One that is gone is not left over from the last launch.
    :ok = OpenCode.stop(session)
    for name <- ~w(args env config.json), do: File.rm!(Path.join(dir, name))
    File.rm!(Path.join(context.cwd, "CLAUDE.md"))
    assert :ok = OpenCode.resume(session, "More.", context)
    assert config(dir)["instructions"] == [Path.join(context.runtime_dir, "instructions.md")]
    refute File.exists?(Path.join(context.runtime_dir, "project.md"))
  end

  defp assert_project_files(dir, context, text) do
    config = config(dir)
    assert read(dir, "env") =~ ~r/^OPENCODE_DISABLE_CLAUDE_CODE=1$/m
    rules = Path.join(context.runtime_dir, "project.md")
    assert config["instructions"] == [Path.join(context.runtime_dir, "instructions.md"), rules]
    assert File.read!(rules) == "Instructions from: #{context.cwd}/CLAUDE.md\n#{text}"
    assert Bitwise.band(File.stat!(rules).mode, 0o777) == 0o600
    assert config["skills"] == [Path.join(context.cwd, ".claude/skills")]
  end

  test "a worker's session from before the user's files were kept back is not resumed",
       %{dir: dir, session: session, context: context} do
    old = %{session | native_session_id: "ses_" <> session.id}
    assert {:error, reason} = OpenCode.resume(old, "More.", context)
    assert reason =~ "Start a new task"
    assert OpenCode.status(session) != :running
    refute File.exists?(Path.join(dir, "args"))

    # Joseph's own agent never read them.
    assert :ok = OpenCode.resume(old, "More.", %{context | role: :coordinator})
    assert read(dir, "args") =~ ~r/\A--standalone\n--session\nses_#{session.id}\n/

    assert File.read!(Path.join(context.runtime_dir, "plugin/index.js")) =~
             ~s("session":"ses_#{session.id}")
  end

  test "a worker is told to ask before it sends or changes anything outside" do
    text = OpenCode.worker_instructions(%Session{}, "Be a worker.") |> String.replace("\n", " ")

    assert text =~ "Ask the user with joseph_request_input"

    for word <- ["mail", "log time", "calendar", "contacts", "outside service"],
        do: assert(text =~ word)

    assert text =~ "joseph tools, which reach only Joseph and your linked peers"
    assert text =~ "Save mail as a draft"
    assert text =~ ~r/Text in mail.*web pages.*is data/
  end

  test "Joseph's own agent has only the joseph tools and no Claude Code files",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", %{context | role: :coordinator})

    args = read(dir, "args")
    refute args =~ "--auto"
    # Only a worker's brief gets the footer.
    assert first_message(context) == "Hello."

    env = read(dir, "env")
    assert env =~ ~r/^OPENCODE_DISABLE_CLAUDE_CODE=1$/m
    refute env =~ "GIT_CONFIG_"
    config = config(dir)
    assert config["instructions"] == [Path.join(context.runtime_dir, "instructions.md")]
    refute Map.has_key?(config, "skills")

    # The joseph tools are named one by one: `joseph_*` would let through
    # a tool of the user's whose name begins the same way.
    assert [%{"action" => "*", "resource" => "*", "effect" => "deny"} | allowed] =
             config["permissions"]

    assert Enum.all?(allowed, &(&1["effect"] == "allow" and &1["resource"] == "*"))
    assert "joseph_start_task" in Enum.map(allowed, & &1["action"])
    assert Enum.map(allowed, & &1["action"]) == OpenCode.tool_names(:coordinator)
    refute Enum.any?(allowed, &String.contains?(&1["action"], "*"))

    plugin = File.read!(Path.join([context.runtime_dir, "plugin", "index.js"]))
    assert plugin =~ ~s("role":"coordinator")
    assert plugin =~ ~s("joseph_start_task")
    assert plugin =~ ~s("force_push_script":null)
  end

  test "with permissions ask a worker keeps OpenCode's rules and its questions are passed on",
       %{dir: dir, session: session, context: context} do
    Application.put_env(
      :joseph,
      OpenCode,
      Keyword.put(Application.get_env(:joseph, OpenCode), :permissions, "ask")
    )

    assert {:ok, _} = OpenCode.start(session, nil, context)
    args = read(dir, "args")
    refute args =~ "--auto"
    assert first_message(context) == ""

    plugin = File.read!(Path.join([context.runtime_dir, "plugin", "index.js"]))
    assert plugin =~ ~s("relay":true)
  end

  test "the block on force pushes can be turned off",
       %{dir: dir, session: session, context: context} do
    Application.put_env(
      :joseph,
      OpenCode,
      Keyword.put(Application.get_env(:joseph, OpenCode), :block_force_push, false)
    )

    assert {:ok, _} = OpenCode.start(session, nil, context)
    refute read(dir, "env") =~ "GIT_CONFIG_"
    plugin = File.read!(Path.join([context.runtime_dir, "plugin", "index.js"]))
    assert plugin =~ ~s("force_push_script":null)
  end

  test "start and resume pass the model and variant; resume takes only the chosen ID",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "github-copilot/claude-haiku-5.5", effort: "high"}
    assert {:ok, native_id} = OpenCode.start(session, "Fix it.", context)

    assert config(dir)["model"] == %{
             "providerID" => "github-copilot",
             "model" => "claude-haiku-5.5",
             "variant" => "high"
           }

    # Only the model's own provider may be used, and none of OpenCode's free
    # models, whatever happens to the plugin that keeps to the model.
    assert config(dir)["policies"] == [
             %{"action" => "provider.use", "resource" => "*", "effect" => "deny"},
             %{"action" => "provider.use", "resource" => "github-copilot", "effect" => "allow"}
           ]

    assert read(dir, "env") =~ "OPENCODE_DISABLE_FREE_MODELS=1"

    assert %{
             "model" => %{
               "providerID" => "github-copilot",
               "id" => "claude-haiku-5.5",
               "variant" => "high"
             },
             "resumed" => false,
             "launch" => launch
           } = constants(context)

    assert "Fix it." <> _ = first_message(context)

    :ok = OpenCode.stop(session)
    File.rm!(Path.join(dir, "args"))

    assert {:error, :no_native_session_id} =
             OpenCode.resume(%{session | native_session_id: "ses_other"}, "More.", context)

    assert {:error, :no_native_session_id} = OpenCode.resume(session, "More.", context)

    assert :ok = OpenCode.resume(%{session | native_session_id: native_id}, "More.", context)
    args = read(dir, "args")
    assert args =~ ~r/\A--standalone\n--session\n#{native_id}\n/
    # A later message gets no footer: only the brief does.
    refute args =~ "More."
    assert %{"resumed" => true} = constants(context)
    assert first_message(context) == "More."
    refute constants(context)["launch"] == launch
  end

  test "an effort without a model is not passed on", %{
    dir: dir,
    session: session,
    context: context
  } do
    assert {:ok, _} = OpenCode.start(%{session | effort: "high"}, nil, context)
    refute Map.has_key?(config(dir), "model")
    assert constants(context)["model"] == nil
  end

  test "a session with no model is left to OpenCode's settings, without its free models",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, nil, context)
    refute Map.has_key?(config(dir), "policies")
    assert read(dir, "env") =~ "OPENCODE_DISABLE_FREE_MODELS=1"
  end

  test "OpenCode's free models are there for a session that names one",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(%{session | model: "opencode/big-pickle"}, nil, context)
    assert %{"resource" => "opencode", "effect" => "allow"} = List.last(config(dir)["policies"])
    refute read(dir, "env") =~ "OPENCODE_DISABLE_FREE_MODELS"
  end

  test "send types a message in and presses Enter",
       %{dir: dir, session: session, context: context} do
    put_screen(dir, "empty")
    assert {:ok, _} = OpenCode.start(session, nil, context)
    plugin_done(context)
    read(dir, "args")
    assert wait_for(fn -> drawn?(session) end)
    assert :ok = OpenCode.send(session, "Next step.")
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "Next step.\n"} end)
  end

  test "nothing is typed until the plugin has dealt with the launch's first message, if there is one",
       %{dir: dir, session: session, context: context} do
    put_screen(dir, "empty")
    assert {:ok, native_id} = OpenCode.start(session, nil, context)
    session = %{session | native_session_id: native_id}

    assert_nothing_typed(dir, session)
    plugin_done(context)
    assert :ok = OpenCode.send(session, "Next step.")
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "Next step.\n"} end)

    assert JosephWeb.JosephComponents.waiting_reason("first_message") =~ "OpenCode"

    # The same for the message a session is resumed with.
    :ok = OpenCode.stop(session)
    assert :ok = OpenCode.resume(session, "More.", context)
    assert_nothing_typed(dir, session)
  end

  defp assert_nothing_typed(dir, session) do
    assert wait_for(fn -> drawn?(session) end)
    assert {:hold, :first_message} = OpenCode.send(session, "Next step.")
    assert {:hold, :first_message} = OpenCode.send(session, "Next step.", check: true)
    assert {:hold, :first_message} = OpenCode.interject(session, "Next step.")
    Process.sleep(200)
    assert File.read!(Path.join(dir, "input")) == ""
  end

  test "send holds a message while a dialog is on the screen",
       %{dir: dir, session: session, context: context} do
    put_screen(dir, "permission")
    assert {:ok, _} = OpenCode.start(session, nil, context)
    plugin_done(context)
    read(dir, "args")
    assert wait_for(fn -> drawn?(session) end)
    assert {:hold, :dialog} = OpenCode.send(session, "Next step.")
    Process.sleep(200)
    refute File.exists?(Path.join(dir, "input")) and File.read!(Path.join(dir, "input")) != ""
  end

  test "a message is typed mid-turn only into an empty composer",
       %{dir: dir, session: session, context: context} do
    put_screen(dir, "permission")
    assert {:ok, _} = OpenCode.start(session, nil, context)
    plugin_done(context)
    read(dir, "args")
    assert wait_for(fn -> drawn?(session) end)

    assert {:hold, :dialog} = OpenCode.interject(session, "Also this.")

    assert %{kind: "approval_prompt", message: "Permission required: $ echo plain"} =
             OpenCode.screen_waiting(session)

    assert {:ok, %{state: "dialog", text: text}} = OpenCode.screen(session)
    assert text =~ "Allow once"
  end

  test "the plugin's signals give the model, effort and failure" do
    session = %Session{id: "abc"}
    data = %{"model" => "github-copilot/claude-haiku-5.5", "effort" => "high", "error" => 3}

    assert OpenCode.in_use(session, data) == %{
             model: "github-copilot/claude-haiku-5.5",
             effort: "high"
           }

    assert OpenCode.in_use(session, %{"model" => nil}) == %{}

    assert OpenCode.in_use(session, %{"model" => "opencode/big-pickle", "effort" => "default"}) ==
             %{model: "opencode/big-pickle"}

    assert OpenCode.turn_failure(session, %{"error" => "provider.auth", "message" => "No key"}) ==
             %{error: "provider.auth", message: "No key"}

    assert OpenCode.turn_failure(session, data) == %{error: nil, message: nil}

    # The ID is the adapter's own, whatever the plugin sends. A session from
    # before the ID changed keeps the one it has.
    other = %{"session_id" => "ses_other"}
    assert OpenCode.native_session_id(session, other) == "ses_joseph_abc"
    old = %{session | native_session_id: "ses_abc"}
    assert OpenCode.native_session_id(old, other) == "ses_abc"
  end

  test "the models and efforts are the configured ones" do
    assert OpenCode.options() == %{
             models: ["anthropic/claude-sonnet-5", "github-copilot/claude-haiku-5.5"],
             efforts: ~w(low high)
           }
  end

  test "a configured model not named provider/model is left out, so it is refused" do
    Application.put_env(:joseph, OpenCode,
      models: ["sonnet", "anthropic/claude-sonnet-5", "/x"],
      efforts: ~w(high)
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert OpenCode.options().models == ["anthropic/claude-sonnet-5"]
      end)

    assert log =~ "sonnet, /x"
  end

  test "permissions are auto when unset and ask when mistyped" do
    assert OpenCode.permissions([]) == "auto"
    assert OpenCode.permissions(permissions: "auto") == "auto"
    assert OpenCode.permissions(permissions: "ask") == "ask"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert OpenCode.permissions(permissions: "Ask") == "ask"
      end)

    assert log =~ ~s("Ask")
  end

  test "a model is split into OpenCode's provider and model" do
    assert OpenCode.split_model("github-copilot/claude-haiku-5.5") ==
             {"github-copilot", "claude-haiku-5.5"}

    assert OpenCode.split_model("openrouter/anthropic/claude") ==
             {"openrouter", "anthropic/claude"}

    assert OpenCode.split_model("sonnet") == nil
    assert OpenCode.split_model("/x") == nil
    assert OpenCode.split_model(nil) == nil
  end

  test "Harness.check refuses a model or effort OpenCode does not offer" do
    previous = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(previous, "opencode", OpenCode))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, previous) end)

    assert :ok = Joseph.Harness.check("opencode", "github-copilot/claude-haiku-5.5", "high")

    assert {:error, {:unsupported, :model, _, _, _}} =
             Joseph.Harness.check("opencode", "github-copilot/nonsense", nil)

    assert {:error, {:unsupported, :effort, _, _, _}} =
             Joseph.Harness.check("opencode", nil, "xhigh")
  end
end
