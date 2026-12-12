defmodule Joseph.Harness.Copilot.ForcePushTest do
  # Runs the preToolUse script Copilot workers get, with sh and grep, on
  # the JSON Copilot gives a hook.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-force-push-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    script = Path.join(dir, "force-push.sh")
    File.write!(script, Copilot.force_push_script())
    on_exit(fn -> File.rm_rf!(dir) end)
    %{script: script, dir: dir}
  end

  # What the hook prints and its exit status for a call of `tool` with
  # `command`, as Copilot's preToolUse input has it.
  defp hook(%{script: script, dir: dir}, command, tool) do
    input =
      Jason.encode!(%{
        sessionId: "s",
        cwd: "/srv/work",
        toolCallId: "call_1",
        toolName: tool,
        toolArgs: %{command: command, description: "Push"}
      })

    file = Path.join(dir, "input.json")
    File.write!(file, input)
    System.cmd("sh", ["-c", "sh \"$1\" < \"$2\"", "sh", script, file])
  end

  defp refused?(context, command, tool \\ "bash") do
    case hook(context, command, tool) do
      {"", 0} ->
        false

      {output, 0} ->
        assert %{"permissionDecision" => "deny", "permissionDecisionReason" => reason} =
                 Jason.decode!(output)

        assert reason =~ "request_input"
        true
    end
  end

  test "a force push is refused wherever the flag stands", context do
    for command <- [
          "git push --force origin main",
          "git push -f",
          "git push origin main -f",
          "git push origin main --force",
          "git push --force-with-lease origin main",
          "git push --force-with-lease=main:abc123 origin main",
          "git push --force-if-includes origin main",
          "git push -uf origin main",
          "git push origin +main",
          "git push origin +HEAD:refs/heads/main",
          "git -C /srv/repo push --force origin main",
          "cd repo && git push origin main --force",
          ~s(git commit -m "wip" && git push -f origin main)
        ] do
      assert refused?(context, command), command
    end
  end

  test "an ordinary push and other commands go through", context do
    for command <- [
          "git push origin main",
          "git push -u origin feature-f",
          "git push --follow-tags origin main",
          "git push origin main --set-upstream",
          "git push origin a+b",
          "git fetch -f && git push origin main",
          "git status --short",
          "rm -f build.log"
        ] do
      refute refused?(context, command), command
    end
  end

  test "only shell tools are looked at", context do
    assert refused?(context, "git push -f", "write_bash")
    refute refused?(context, "git push -f", "view")
    refute refused?(context, "git push -f", "joseph-complete_task")
  end

  test "input that is not what Copilot sends lets the call through", %{dir: dir, script: script} do
    file = Path.join(dir, "input.json")
    File.write!(file, "not json")
    assert {"", 0} = System.cmd("sh", ["-c", "sh \"$1\" < \"$2\"", "sh", script, file])
  end
end
