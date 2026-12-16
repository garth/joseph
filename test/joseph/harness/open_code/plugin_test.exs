defmodule Joseph.Harness.OpenCode.PluginTest do
  # Runs the plugin OpenCode loads under node, with a stand-in for its
  # plugin context and for the joseph command.
  use ExUnit.Case, async: true

  alias Joseph.Harness.{Copilot, OpenCode}

  @node System.find_executable("node")

  if @node == nil do
    @moduletag skip: "node is not installed"
  end

  # Records each call and its standard input, one to a line, and answers
  # a permission question about `rm` with a refusal and any other with an
  # allowance. With a file `slow` beside it, a signal takes half a second.
  @cli """
  #!/bin/sh
  input=$(cat)
  [ "$1" = signal ] && [ -f "$(dirname "$0")/slow" ] && sleep 0.5
  printf '%s %s %s\\n' "$1" "$2" "$input" >> "$(dirname "$0")/calls"
  if [ "$1" = permission ]; then
    case "$input" in
      *rm*) echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Not that."}}}' ;;
      *) echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}' ;;
    esac
  fi
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-plugin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cli = Path.join(dir, "joseph")
    File.write!(cli, @cli)
    File.chmod!(cli, 0o755)
    force_push = Path.join(dir, "force-push.sh")
    File.write!(force_push, Copilot.force_push_script())
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, cli: cli, force_push: force_push}
  end

  defp run(dir, constants, script) do
    plugin = Path.join(dir, "index.mjs")
    File.write!(plugin, OpenCode.plugin_source(constants))
    script_file = Path.join(dir, "script.json")
    File.write!(script_file, Jason.encode!(script))
    driver = Path.expand("test/support/fixtures/open_code/plugin_driver.mjs")

    {output, 0} = System.cmd(@node, [driver, plugin, script_file])
    decided = output |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()

    calls =
      case File.read(Path.join(dir, "calls")) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _ -> []
      end

    {decided, calls}
  end

  defp event(type, data), do: %{"type" => type, "data" => Map.put(data, "sessionID", "ses_1")}

  test "turn boundaries of its own session become signals, in order",
       %{dir: dir, cli: cli} do
    model = %{"id" => "claude-haiku-5.5", "providerID" => "github-copilot", "variant" => "high"}

    events = [
      event("session.created", %{"model" => model}),
      event("session.execution.started", %{}),
      event("session.text.ended", %{"text" => "Working."}),
      %{"type" => "session.execution.started", "data" => %{"sessionID" => "ses_other"}},
      event("session.text.ended", %{"text" => "All done."}),
      event("session.execution.succeeded", %{}),
      event("session.execution.started", %{}),
      event("session.execution.failed", %{
        "error" => %{"type" => "provider.auth", "message" => "No key."}
      }),
      event("session.execution.interrupted", %{"reason" => "shutdown"})
    ]

    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil
    }

    {[], calls} = run(dir, constants, %{events: events, questions: []})

    signals =
      Enum.map(calls, fn line ->
        ["signal", event, json] = String.split(line, " ", parts: 3)
        {event, Jason.decode!(json)}
      end)

    used = %{
      "session_id" => "ses_1",
      "model" => "github-copilot/claude-haiku-5.5",
      "effort" => "high"
    }

    assert signals == [
             {"ready", %{"session_id" => "ses_1"}},
             {"turn_started", used},
             {"turn_ended", Map.put(used, "last_assistant_message", "All done.")},
             {"turn_started", used},
             {"turn_failed",
              Map.merge(used, %{"error" => "provider.auth", "message" => "No key."})},
             {"turn_ended", Map.put(used, "interrupted", "shutdown")}
           ]
  end

  test "a worker is refused a force push, and its other questions go to the server",
       %{dir: dir, cli: cli, force_push: force_push} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: true,
      force_push_script: force_push
    }

    questions = [
      %{
        "action" => "shell",
        "resources" => ["git push --force origin main"],
        "effect" => "allow"
      },
      %{"action" => "shell", "resources" => ["ls"], "effect" => "allow"},
      %{"action" => "shell", "resources" => ["ls -la"], "effect" => "ask"},
      %{
        "action" => "shell",
        "resources" => ["rm -rf x"],
        "effect" => "ask",
        "metadata" => %{"a" => 1}
      },
      %{
        "action" => "edit",
        "resources" => ["/a"],
        "effect" => "ask",
        "metadata" => %{"diff" => "-x"}
      },
      %{"action" => "external_directory", "resources" => ["/a", "/b"], "effect" => "ask"},
      %{"action" => "webfetch", "resources" => ["https://example.org"], "effect" => "ask"}
    ]

    {decided, calls} = run(dir, constants, %{events: [], questions: questions})

    assert [%{"effect" => "deny", "message" => refusal}, allowed, relayed, refused | others] =
             decided

    assert refusal =~ "force"
    assert allowed == %{"effect" => "allow", "message" => nil}
    assert relayed == %{"effect" => "allow", "message" => nil}
    assert refused == %{"effect" => "deny", "message" => "Not that."}
    assert length(others) == 3

    # What each is about goes under the name the web app gives it.
    asked = for "permission " <> rest <- calls, do: rest |> String.trim() |> Jason.decode!()

    assert asked == [
             %{"tool_name" => "shell", "tool_input" => %{"command" => "ls -la"}},
             %{"tool_name" => "shell", "tool_input" => %{"command" => "rm -rf x", "a" => 1}},
             %{"tool_name" => "edit", "tool_input" => %{"path" => "/a", "diff" => "-x"}},
             %{"tool_name" => "external_directory", "tool_input" => %{"paths" => ["/a", "/b"]}},
             %{"tool_name" => "webfetch", "tool_input" => %{"url" => "https://example.org"}}
           ]
  end

  test "a tool waits for the signals of its turn to reach the server",
       %{dir: dir, cli: cli} do
    File.write!(Path.join(dir, "slow"), "")

    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil
    }

    events = [event("session.execution.started", %{})]
    questions = [%{"action" => "joseph_request_input", "resources" => ["*"], "effect" => "allow"}]
    {_decided, calls} = run(dir, constants, %{events: events, questions: questions})

    assert [
             "signal ready " <> _,
             "signal turn_started " <> _,
             "decided joseph_request_input"
           ] = calls
  end

  test "without the relay a question is left to OpenCode", %{dir: dir, cli: cli} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil
    }

    questions = [%{"action" => "shell", "resources" => ["ls"], "effect" => "ask"}]
    {decided, calls} = run(dir, constants, %{events: [], questions: questions})
    assert decided == [%{"effect" => "ask", "message" => nil}]
    refute Enum.any?(calls, &String.starts_with?(&1, "permission"))
  end

  test "Joseph's own agent may use only the joseph tools", %{dir: dir, cli: cli} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "coordinator",
      relay: true,
      force_push_script: nil
    }

    questions = [
      %{"action" => "joseph_start_task", "resources" => ["*"], "effect" => "allow"},
      %{"action" => "shell", "resources" => ["ls"], "effect" => "allow"},
      %{"action" => "read", "resources" => ["/etc/hostname"], "effect" => "ask"}
    ]

    {decided, _calls} = run(dir, constants, %{events: [], questions: questions})

    assert [
             %{"effect" => "allow", "message" => nil},
             %{"effect" => "deny", "message" => "Joseph has only the joseph tools."},
             %{"effect" => "deny"}
           ] = decided
  end
end
