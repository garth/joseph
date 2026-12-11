defmodule Joseph.Harness.ClaudeCode.TranscriptTest do
  # The fixture is written by hand in the format Claude Code 2.1.331
  # writes. Not async: the folder of transcripts is application config.
  use ExUnit.Case

  alias Joseph.Harness.ClaudeCode
  alias Joseph.Harness.ClaudeCode.Transcript
  alias Joseph.Sessions.Session

  @fixture Path.expand("../../../support/fixtures/claude_code/transcript.jsonl", __DIR__)
  @native_id "5f0c2a9e-3b1d-4c7a-9e2f-6a8b7c9d0e1f"

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-transcripts-#{System.unique_integer([:positive])}")
    project = Path.join(dir, "-srv-work-export")
    File.mkdir_p!(project)
    Application.put_env(:joseph, ClaudeCode, projects_dir: dir)

    on_exit(fn ->
      Application.delete_env(:joseph, ClaudeCode)
      File.rm_rf!(dir)
    end)

    %{
      dir: dir,
      project: project,
      path: Path.join(project, @native_id <> ".jsonl"),
      session: %Session{id: Ecto.UUID.generate(), native_session_id: @native_id}
    }
  end

  defp line(entry), do: Jason.encode!(entry) <> "\n"

  describe "a transcript" do
    setup %{path: path} do
      File.cp!(@fixture, path)
      :ok
    end

    test "reads as the conversation in order, without the bookkeeping", %{session: session} do
      assert {:ok, %{entries: entries, total: 11, earlier: false, skipped: 1}} =
               Transcript.read(session, limit: 100)

      assert Enum.map(entries, &{&1.n, &1.kind}) == [
               {1, "input"},
               {2, "said"},
               {3, "tool_call"},
               {4, "tool_result"},
               {5, "input"},
               {6, "tool_call"},
               {7, "tool_call"},
               {8, "tool_result"},
               {9, "tool_result"},
               {10, "said"},
               {11, "turn_ended"}
             ]

      assert Enum.at(entries, 0) == %{
               n: 1,
               kind: "input",
               at: "2026-11-03T09:00:00.000Z",
               text: "Find out why the nightly export fails and fix it."
             }

      assert Enum.at(entries, 1).text == "I'll look at the export job's last run first."
      assert Enum.at(entries, 9).text =~ "Should I ask for a new one"
      assert Enum.at(entries, 10).text == "The turn ended after 20 seconds."
    end

    test "gives a tool call its name and its input, one argument to a line",
         %{session: session} do
      {:ok, %{entries: [call]}} = Transcript.read(session, after: 2, before: 4)

      assert %{n: 3, kind: "tool_call", tool: "Bash", at: "2026-11-03T09:00:04.000Z"} = call

      assert call.text ==
               "command: EXPORT_API_TOKEN=tok_live_4f9a8b7c6d5e ./bin/export --dry-run\n" <>
                 "tail -n 5 log/export.log\n" <>
                 "description: Run the export dry and read its log"

      {:ok, %{entries: [read]}} = Transcript.read(session, after: 5, before: 7)
      assert read.text == "file_path: /srv/work/export/config/export.yml\nlimit: 40"
    end

    test "ties a result to its call, in whatever order results arrive", %{session: session} do
      {:ok, %{entries: entries}} = Transcript.read(session, limit: 100)

      assert %{kind: "tool_result", tool: "Bash", call: 3, error: true} = Enum.at(entries, 3)

      assert %{
               tool: "mcp__joseph__complete_task",
               call: 7,
               error: true,
               text: "Connection closed"
             } =
               Enum.at(entries, 7)

      result = Enum.at(entries, 8)
      assert %{tool: "Read", call: 6} = result
      refute Map.has_key?(result, :error)
      assert result.text == "endpoint: https://export.example.test/v1\nretries: 3\n[image]"
    end

    test "shows a message typed in during a turn, and not a subagent's report",
         %{session: session} do
      {:ok, %{entries: entries}} = Transcript.read(session, limit: 100)

      assert %{kind: "input", text: "Also check the staging export."} = Enum.at(entries, 4)
      refute Enum.any?(entries, &(&1.text =~ "subagent"))
      refute Enum.any?(entries, &(&1.text =~ "system-reminder"))
    end

    test "gives the most recent entries, and pages back", %{session: session} do
      assert {:ok, %{entries: latest, total: 11, earlier: true}} =
               Transcript.read(session, limit: 3)

      assert Enum.map(latest, & &1.n) == [9, 10, 11]

      assert {:ok, %{entries: before, earlier: true}} =
               Transcript.read(session, limit: 3, before: 9)

      assert Enum.map(before, & &1.n) == [6, 7, 8]
      assert {:ok, %{entries: [], total: 11}} = Transcript.read(session, after: 11)
    end

    test "keeps its numbers when the transcript grows", %{session: session, path: path} do
      {:ok, %{entries: before}} = Transcript.read(session, limit: 100)

      File.write!(
        path,
        line(%{
          type: "user",
          isSidechain: false,
          message: %{role: "user", content: "Use the service account."},
          timestamp: "2026-11-03T09:05:00.000Z"
        }),
        [:append]
      )

      assert {:ok, %{entries: [new], total: 12}} = Transcript.read(session, after: 11)
      assert %{n: 12, kind: "input", text: "Use the service account."} = new

      {:ok, %{entries: later}} = Transcript.read(session, limit: 100)
      assert Enum.take(later, 11) == before
    end

    test "reads a long entry whole and leaves the shortening to the caller",
         %{session: session, path: path} do
      output = String.duplicate("line of build output\n", 5_000)

      File.write!(
        path,
        line(%{
          type: "user",
          isSidechain: false,
          message: %{
            role: "user",
            content: [%{type: "tool_result", tool_use_id: "toolu_01AAA", content: output}]
          },
          timestamp: "2026-11-03T09:06:00.000Z"
        }),
        [:append]
      )

      assert {:ok, %{entries: [entry]}} = Transcript.read(session, limit: 1)
      assert entry.text == output

      assert [%{truncated: true, chars: 105_000, text: text}] =
               Joseph.Transcript.present([entry])

      assert String.length(text) < 1_100
    end

    test "counts a line it cannot read and carries on", %{session: session, path: path} do
      File.write!(path, ~s({"type":"assistant","message":{"content":[{"type":"text","te), [
        :append
      ])

      assert {:ok, %{total: 11, skipped: 2}} = Transcript.read(session)
    end

    test "summarised conversation is marked as such", %{session: session, path: path} do
      File.write!(
        path,
        line(%{
          type: "user",
          isSidechain: false,
          isCompactSummary: true,
          message: %{role: "user", content: "This session is being continued. Summary: …"},
          timestamp: "2026-11-03T10:00:00.000Z"
        }),
        [:append]
      )

      assert {:ok, %{entries: [%{kind: "compacted", text: "This session is being" <> _}]}} =
               Transcript.read(session, limit: 1)
    end

    test "is what the adapter's transcript/2 gives", %{session: session} do
      assert {:ok, %{entries: [%{n: 11}], total: 11}} = ClaudeCode.transcript(session, limit: 1)
    end
  end

  describe "finding the transcript" do
    test "a session with no transcript is missing", %{session: session} do
      assert {:error, :missing} = Transcript.read(session)
    end

    test "a session that was never launched has not started", %{session: session} do
      assert {:error, :not_started} = Transcript.read(%{session | native_session_id: nil})
    end

    test "a missing folder of transcripts is no transcript", %{session: session} do
      Application.put_env(:joseph, ClaudeCode, projects_dir: "/nonexistent/joseph/projects")
      assert {:error, :missing} = Transcript.read(session)
    end

    test "only a session ID the server made is looked for", %{session: session, dir: dir} do
      File.write!(Path.join(dir, "secret.jsonl"), line(%{type: "user", message: %{content: "x"}}))

      for id <- ["../secret", "*", "native-" <> session.id, ""] do
        assert {:error, :not_started} = Transcript.read(%{session | native_session_id: id})
      end
    end

    test "a link in place of the transcript is not followed",
         %{session: session, path: path, dir: dir} do
      target = Path.join(dir, "elsewhere.jsonl")
      File.cp!(@fixture, target)
      File.ln_s!(target, path)

      assert {:error, :missing} = Transcript.read(session)
    end

    test "the latest is read when two folders hold one", %{session: session, path: path, dir: dir} do
      File.cp!(@fixture, path)
      File.touch!(path, System.os_time(:second) - 60)

      other = Path.join(dir, "-srv-work-other")
      File.mkdir_p!(other)

      File.write!(
        Path.join(other, @native_id <> ".jsonl"),
        line(%{type: "user", message: %{role: "user", content: "The newer one."}})
      )

      assert {:ok, %{entries: [%{text: "The newer one."}], total: 1}} = Transcript.read(session)
    end
  end

  describe "a compaction Claude Code turned down" do
    # As Claude Code 2.1.331 wrote them: the refusal as the output of a
    # local command, and a compaction that worked as a boundary and a
    # `user` entry with its output.
    @refused %{
      "type" => "system",
      "subtype" => "local_command",
      "content" => "<local-command-stdout>Not enough messages to compact.</local-command-stdout>",
      "commandRun" => %{"command" => "compact", "args" => ""},
      "timestamp" => "2026-12-11T06:58:57.080Z"
    }

    @worked [
      %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "content" => "Conversation compacted",
        "timestamp" => "2026-12-11T06:59:23.100Z"
      },
      %{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" =>
            "<local-command-stdout>\e[2mCompacted (ctrl+o to see full summary)\e[22m</local-command-stdout>"
        },
        "timestamp" => "2026-12-11T06:59:23.200Z"
      }
    ]

    test "is found with what it said", %{path: path, session: session} do
      File.write!(path, line(@refused))
      {:ok, since, 0} = DateTime.from_iso8601("2026-12-11T06:58:57.000Z")

      assert Transcript.compact_failure(session, since) == "Not enough messages to compact."
    end

    test "is not one asked for earlier", %{path: path, session: session} do
      File.write!(path, line(@refused))
      {:ok, since, 0} = DateTime.from_iso8601("2026-12-11T06:59:20.000Z")

      assert Transcript.compact_failure(session, since) == nil
    end

    test "is not a compaction that worked", %{path: path, session: session} do
      File.write!(path, Enum.map_join(@worked, &line/1))
      {:ok, since, 0} = DateTime.from_iso8601("2026-12-11T06:59:20.000Z")

      assert Transcript.compact_failure(session, since) == nil
    end

    test "is nothing when there is no transcript", %{session: session} do
      assert Transcript.compact_failure(session, DateTime.utc_now()) == nil
    end
  end
end
