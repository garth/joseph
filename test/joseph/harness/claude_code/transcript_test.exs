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
      # Kept for Joseph.Transcript.present/2, which masks them as data.
      assert %{"command" => "EXPORT_API_TOKEN=" <> _, "description" => _} = call.arguments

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

    test "a sandboxed agent's transcript is one in its own home alone",
         %{session: session, dir: dir} do
      session = %{session | sandbox: true}
      projects = Transcript.projects_dir(session)
      on_exit(fn -> Joseph.Sandbox.remove(session.id) end)
      name = session.native_session_id <> ".jsonl"

      # A folder of transcripts that is a link out of the home is not read.
      File.mkdir_p!(Path.join(dir, "elsewhere"))
      File.cp!(@fixture, Path.join([dir, "elsewhere", name]))
      File.mkdir_p!(projects)
      File.ln_s!(Path.join(dir, "elsewhere"), Path.join(projects, "linked"))
      assert {:error, :missing} = Transcript.read(session)

      File.mkdir_p!(Path.join(projects, "own"))
      File.cp!(@fixture, Path.join([projects, "own", name]))
      assert {:ok, %{total: 11}} = Transcript.read(session)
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

  # An agent in the sandbox can put anything where its transcript is, at
  # any moment, so the server reads only the file it has opened and
  # checked.
  describe "a sandboxed agent's transcript" do
    setup %{session: session} do
      session = %{session | sandbox: true}
      project = Path.join(Transcript.projects_dir(session), "-srv-work-export")
      File.mkdir_p!(project)
      on_exit(fn -> Joseph.Sandbox.remove(session.id) end)
      path = Path.join(project, session.native_session_id <> ".jsonl")
      File.cp!(@fixture, path)
      %{session: session, path: path}
    end

    # Puts `this` in the transcript's place once the server has looked at
    # it and before it opens it.
    defp swap(this), do: Process.put({Joseph.Harness.TranscriptFile, :before_open}, this)

    defp said(text, model \\ "claude-opus-5-5") do
      line(%{
        type: "assistant",
        message: %{role: "assistant", model: model, content: [%{type: "text", text: text}]}
      })
    end

    test "reads as the same file does outside the sandbox",
         %{session: session, path: path, project: project} do
      # Lines of many lengths, longer together than what is read at once.
      lines =
        for n <- 1..400 do
          said(String.duplicate("line #{n} ", rem(n * 37, 211) + 1))
        end

      text = File.read!(@fixture) <> Enum.join(lines) <> String.trim_trailing(said("the end"))
      assert byte_size(text) > 3 * 64 * 1024
      File.write!(path, text)
      File.write!(Path.join(project, Path.basename(path)), text)

      assert {:ok, %{total: 412, skipped: 1} = inside} = Transcript.read(session, limit: 500)
      assert Transcript.read(%{session | sandbox: false}, limit: 500) == {:ok, inside}
      assert List.last(inside.entries).text == "the end"

      assert {:ok, %{entries: [%{n: 411}], earlier: true}} =
               Transcript.read(session, limit: 1, before: 412)
    end

    test "is not read through a link put in its place after the look",
         %{session: session, path: path, dir: dir} do
      elsewhere = Path.join(dir, "elsewhere.jsonl")
      File.write!(elsewhere, said("Something of the user's."))

      swap(fn path ->
        File.rm!(path)
        File.ln_s!(elsewhere, path)
      end)

      for {read, refused} <- [
            {fn -> Transcript.read(session) end, {:error, :missing}},
            {fn -> Transcript.tail(session, 1024) end, {:error, :missing}},
            {fn -> ClaudeCode.in_use(session, %{}) end, %{}}
          ] do
        # The transcript is a plain file again each time the server looks.
        File.rm!(path)
        File.write!(path, said("Its own."))
        assert read.() == refused
        assert File.read_link!(path) == elsewhere
      end
    end

    test "is not read through a folder that became a link after the look",
         %{session: session, path: path, dir: dir} do
      elsewhere = Path.join(dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, Path.basename(path)), said("Something of the user's."))

      swap(fn path ->
        File.rm_rf!(Path.dirname(path))
        File.ln_s!(elsewhere, Path.dirname(path))
      end)

      assert Transcript.read(session) == {:error, :missing}
      assert ClaudeCode.in_use(session, %{}) == %{}
    end

    test "is not waited for when a FIFO is put in its place", %{session: session, path: path} do
      swap(fn path ->
        File.rm!(path)
        {_, 0} = System.cmd("mkfifo", [path])
      end)

      # A read of a FIFO with no writer would wait for ever. The server
      # gives the open up after `Joseph.VerifiedFile`'s time for it.
      assert Transcript.read(session) == {:error, :missing}
      assert File.lstat!(path).type == :other
    end

    test "is not read when the file has another name somewhere",
         %{session: session, path: path, dir: dir} do
      elsewhere = Path.join(dir, "elsewhere.jsonl")
      File.write!(elsewhere, said("Something of the user's."))
      File.rm!(path)
      File.ln!(elsewhere, path)

      assert Transcript.read(session) == {:error, :missing}
      assert ClaudeCode.in_use(session, %{}) == %{}
    end

    test "gives the model of its last reply from its end", %{session: session, path: path} do
      File.write!(path, said("One.", "claude-haiku-5-5") <> said("Two.", "claude-opus-5-5"))

      assert ClaudeCode.in_use(session, %{"effort" => %{"level" => "high"}}) ==
               %{model: "claude-opus-5-5", effort: "high"}

      text = File.read!(path)
      assert Transcript.tail(session, 10) == {:ok, binary_part(text, byte_size(text) - 10, 10)}
      assert Transcript.tail(session, 1_000_000) == {:ok, text}

      # The path a hook gives is never read for it.
      File.rm!(path)
      assert ClaudeCode.in_use(session, %{"transcript_path" => @fixture}) == %{}
    end

    test "skips a line that is too long to hold, and reads the rest",
         %{session: session, path: path} do
      File.write!(path, said("Before."))
      long = String.duplicate("A", 1024 * 1024)

      File.open!(path, [:append], fn file ->
        IO.binwrite(file, ~s({"type":"assistant","padding":"))
        for _ <- 1..65, do: IO.binwrite(file, long)
        IO.binwrite(file, ~s("}\n) <> said("After."))
      end)

      assert {:ok, %{entries: [%{text: "Before."}, %{text: "After."}], total: 2, skipped: 1}} =
               Transcript.read(session)
    end

    test "is too large beyond the limit, and is not read", %{session: session, path: path} do
      # The file is as long as that without holding anything.
      File.open!(path, [:write], fn file ->
        :ok = :file.pwrite(file, 256 * 1024 * 1024, "\n")
      end)

      assert Transcript.read(session) == {:error, :too_large}
    end
  end
end
