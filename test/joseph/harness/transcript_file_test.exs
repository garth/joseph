defmodule Joseph.Harness.TranscriptFileTest do
  # A sandboxed Codex or Copilot can put anything where its transcript is,
  # at any moment, so the server reads only the file it has opened and
  # checked. Claude Code's transcript has the same tests, and those of the
  # limits, in its own file. Not async: the folders are application config.
  use ExUnit.Case

  alias Joseph.Harness.{Codex, Copilot, TranscriptFile}
  alias Joseph.Sandbox
  alias Joseph.Sessions.Session

  @turn "0198a3c4-0000-7000-8000-000000000001"

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-transcripts-#{System.unique_integer([:positive])}")
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    Application.put_env(:joseph, Sandbox, user_home: home)

    session = %Session{
      id: Ecto.UUID.generate(),
      native_session_id: Ecto.UUID.generate(),
      sandbox: true
    }

    on_exit(fn ->
      Sandbox.remove(session.id)
      Application.delete_env(:joseph, Sandbox)
      File.rm_rf!(dir)
    end)

    %{dir: dir, session: session}
  end

  defp lines(entries), do: Enum.map_join(entries, &(Jason.encode!(&1) <> "\n"))

  # Where each agent keeps the transcript in the task's home, what it holds
  # there, and each way the server reads it with what comes back when there
  # is none.
  defp transcripts(session) do
    home = Sandbox.home(session.id)
    id = session.native_session_id

    [
      {Path.join(home, ".codex/sessions/2026/12/27/rollout-1-#{id}.jsonl"),
       lines([
         %{type: "turn_context", payload: %{model: "invented", effort: "high"}},
         %{type: "event_msg", payload: %{type: "task_complete", turn_id: @turn}}
       ]),
       [
         {fn -> Codex.Transcript.read(session) end, {:error, :missing}},
         {fn -> Codex.Transcript.last_turn_context(session) end, %{}},
         {fn -> Codex.Transcript.turn_outcome(session, @turn) end, :pending}
       ]},
      {Path.join(home, ".copilot/session-state/#{id}/events.jsonl"),
       lines([
         %{type: "session.start", data: %{}},
         %{type: "session.error", data: %{message: "invented", errorType: "query"}}
       ]),
       [
         {fn -> Copilot.Transcript.read(session) end, {:error, :missing}},
         {fn -> Copilot.Transcript.pending_permissions(session) end, {:error, :missing}},
         {fn -> Copilot.Transcript.turn_outcome(session) end, :pending}
       ]}
    ]
  end

  # Every read of every transcript, each with `swap` done to the file once
  # the server has looked at it and before it opens it.
  defp each_read(session, swap) do
    for {path, text, reads} <- transcripts(session), {read, none} <- reads do
      File.rm_rf!(Path.dirname(path))
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)

      Process.delete({TranscriptFile, :before_open})
      refute read.() == none, "#{path} was not read as it is"

      Process.put({TranscriptFile, :before_open}, fn ^path -> swap.(path, text) end)
      assert read.() == none
    end
  end

  test "is not read through a link put in its place after the look", %{dir: dir} = context do
    elsewhere = Path.join(dir, "elsewhere.jsonl")

    each_read(context.session, fn path, text ->
      File.write!(elsewhere, text)
      File.rm!(path)
      File.ln_s!(elsewhere, path)
    end)
  end

  test "is not read through a folder that became a link after the look", %{dir: dir} = context do
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)

    each_read(context.session, fn path, text ->
      File.write!(Path.join(elsewhere, Path.basename(path)), text)
      File.rm_rf!(Path.dirname(path))
      File.ln_s!(elsewhere, Path.dirname(path))
    end)
  end

  test "is not read when the file has another name somewhere", %{dir: dir} = context do
    elsewhere = Path.join(dir, "elsewhere.jsonl")

    each_read(context.session, fn path, text ->
      File.write!(elsewhere, text)
      File.rm!(path)
      File.ln!(elsewhere, path)
    end)
  end

  test "is not waited for when a FIFO is put in its place", context do
    each_read(context.session, fn path, _text ->
      File.rm!(path)
      {_, 0} = System.cmd("mkfifo", [path])
    end)
  end
end
