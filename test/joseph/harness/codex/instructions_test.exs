defmodule Joseph.Harness.Codex.InstructionsTest do
  @moduledoc """
  A Codex worker gets the rules every worker gets, with the reporting
  rule said before and after them, and its brief followed by it once
  more. A Claude Code worker's instructions are left as they were.
  """

  use Joseph.DataCase

  alias Joseph.Harness
  alias Joseph.Harness.Codex
  alias Joseph.Sessions

  setup do
    harnesses = Application.get_env(:joseph, :harnesses)
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "codex", Codex))
    :ok
  end

  setup do
    {:ok, session} =
      Sessions.create_session(%{kind: "worker", name: "a task", harness: "codex"})

    %{session: session}
  end

  # The same session's instructions in either harness, so that the paths
  # in them are the same.
  defp worker(session, harness), do: Harness.context(%{session | harness: harness}).instructions

  test "a Codex worker is told at the start and at the end how its turn must end",
       %{session: session} do
    instructions = worker(session, "codex")
    shared = worker(session, "claude-code")

    assert String.starts_with?(
             instructions,
             "Nobody reads this terminal: not the user and not Joseph."
           )

    assert instructions =~ ~s[await tools.mcp__joseph__complete_task({outcome: "..."})]
    assert instructions =~ ~s[await tools.mcp__joseph__request_input({question: "..."})]
    assert instructions =~ ~s[await tools.mcp__joseph__fail_task({reason: "..."})]

    assert instructions =~
             ~s[await tools.mcp__joseph__report_waiting({reason: "...", minutes: 60})]

    assert instructions =~ "request_user_input_async"
    assert instructions =~ ~r/must hold the result itself/

    # The shared rules sit whole between the opening and the closing.
    assert instructions =~ shared

    [_, closing] = String.split(instructions, shared, parts: 2)

    assert closing =~
             ~r/check that you called complete_task, request_input,\s+report_waiting or fail_task/

    assert closing =~ ~r/put the result itself in outcome/
  end

  test "every worker is told that the outcome holds the result itself", %{session: session} do
    shared = worker(session, "claude-code")

    refute shared =~ "not the user and not Joseph"
    refute shared =~ "tools.mcp__joseph__"
    assert shared =~ ~r/put\s+the result itself in it: the answer, the figures/
  end

  test "a Codex brief is followed by the reporting rule" do
    brief = Codex.brief("What is 17 × 23?\n")

    assert String.starts_with?(brief, "What is 17 × 23?\n\n---\nFrom the Joseph server:")
    assert brief =~ ~r/the result itself \(the answer,\s+figures, findings, links\) in outcome/
    assert Codex.brief(nil) == nil
  end

  test "the reminder and complete_task's outcome ask for the result itself" do
    assert Sessions.Server.nudge() =~ ~r/with the result itself in outcome/

    tool =
      Enum.find(
        Joseph.MCP.Tools.list(%Joseph.Sessions.Session{kind: "worker"}),
        &(&1.name == "complete_task")
      )

    assert tool.inputSchema.properties.outcome.description =~ "The result itself"
  end
end
