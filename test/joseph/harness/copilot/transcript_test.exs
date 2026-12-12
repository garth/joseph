defmodule Joseph.Harness.Copilot.TranscriptTest do
  use ExUnit.Case, async: false

  alias Joseph.Harness.Copilot
  alias Joseph.Harness.Copilot.Transcript
  alias Joseph.Sessions.Session

  @id "0bc88cf8-4093-4b74-a1f3-d7e2844d78d4"

  setup do
    home =
      Path.join(System.tmp_dir!(), "joseph-copilot-home-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, Copilot, home: home)

    on_exit(fn ->
      Application.delete_env(:joseph, Copilot)
      File.rm_rf!(home)
    end)

    %{home: home, session: %Session{id: Ecto.UUID.generate(), native_session_id: @id}}
  end

  defp log(home, fixture, id \\ @id) do
    dir = Path.join([home, "session-state", id])
    File.mkdir_p!(dir)
    File.cp!("test/support/fixtures/copilot/#{fixture}", Path.join(dir, "events.jsonl"))
  end

  test "a session with no ID has no log, and one whose log is gone is missing",
       %{session: session} do
    assert Transcript.read(%{session | native_session_id: nil}) == {:error, :not_started}
    assert Transcript.read(session) == {:error, :missing}
  end

  test "reads what the agent was given, said and did", %{home: home, session: session} do
    log(home, "events.jsonl")

    assert {:ok, %{entries: entries, skipped: 0}} = Transcript.read(session)

    assert [
             %{kind: "input", text: "Write the date to now.txt, then report."},
             %{kind: "tool_call", tool: "bash", text: "command: date > now.txt\n" <> _},
             %{kind: "tool_result", tool: "bash", text: "\n<shellId: 0 completed" <> _},
             %{kind: "tool_call", tool: "joseph-complete_task", text: "outcome: Done."},
             %{
               kind: "tool_result",
               tool: "joseph-complete_task",
               error: true,
               text: "Permission denied"
             },
             %{kind: "said", text: "The date is in now.txt."}
           ] = entries
  end

  test "the model and effort in use are the latest the log names", %{home: home, session: session} do
    log(home, "events.jsonl")
    assert Transcript.in_use(session) == %{model: "claude-sonnet-5.5", effort: "high"}
    assert Copilot.in_use(session, %{}) == %{model: "claude-sonnet-5.5", effort: "high"}
  end

  test "the last reply is the agent's text in the latest turn", %{home: home, session: session} do
    log(home, "events.jsonl")
    assert Transcript.last_message(session) == "The date is in now.txt."
    assert Copilot.last_message(session, %{}) == "The date is in now.txt."

    log(home, "failed.jsonl")
    assert Transcript.last_message(session) == nil
  end

  test "a turn that ended in an error is failed, one that ended is completed",
       %{home: home, session: session} do
    log(home, "events.jsonl")
    assert Transcript.turn_outcome(session) == :completed

    log(home, "failed.jsonl")

    assert {:failed, %{error: "query", message: "Could not connect" <> _}} =
             Transcript.turn_outcome(session)

    assert {:ok, %{entries: [_input, %{kind: "turn_ended", text: "The turn failed: " <> _}]}} =
             Transcript.read(session)
  end

  test "model_failed becomes turn_failed only once the log has the error",
       %{home: home, session: session} do
    running = %{session | status: "running"}
    log(home, "events.jsonl")
    assert Copilot.signal(running, "model_failed", %{}) == :ignore

    log(home, "failed.jsonl")

    assert {:ok, "turn_failed",
            %{"error" => "query", "message" => "Could not connect" <> _} = data} =
             Copilot.signal(running, "model_failed", %{})

    assert data["last_assistant_message"] == data["message"]
    assert Copilot.turn_failure(running, data) == %{error: "query", message: data["message"]}

    # A session that is no longer in a turn takes no failure.
    assert Copilot.signal(%{running | status: "idle"}, "model_failed", %{}) == :ignore
    assert Copilot.signal(running, "turn_ended", %{"a" => 1}) == {:ok, "turn_ended", %{"a" => 1}}
  end

  test "a limit is named as Joseph.Usage knows limits" do
    assert Transcript.failure(%{"errorType" => "rate_limit", "message" => "x"}).error ==
             "rate_limit"

    assert Transcript.failure(%{"errorType" => "query", "statusCode" => 429, "message" => "x"}).error ==
             "rate_limit"

    assert Transcript.failure(%{
             "errorType" => "query",
             "message" => "You've hit your session rate limit."
           }).error == "rate_limit"

    assert Transcript.failure(%{"errorType" => "quota_exceeded", "message" => "x"}).error ==
             "usage_limit_exceeded"

    assert Transcript.failure(%{"message" => "x"}).error == nil
  end

  test "only a plain file is read", %{home: home, session: session} do
    dir = Path.join([home, "session-state", @id])
    File.mkdir_p!(dir)

    File.ln_s!(
      Path.expand("test/support/fixtures/copilot/events.jsonl"),
      Path.join(dir, "events.jsonl")
    )

    assert Transcript.read(session) == {:error, :missing}
  end
end
