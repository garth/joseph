defmodule Joseph.Harness.OpenCode.TranscriptTest do
  use ExUnit.Case

  alias Joseph.Harness.OpenCode
  alias Joseph.Harness.OpenCode.Transcript
  alias Joseph.Sessions.Session

  @fixture "test/support/fixtures/open_code/export.json"

  defp export, do: @fixture |> File.read!() |> Jason.decode!()

  test "an export becomes numbered entries" do
    window = Transcript.window(export(), limit: 100)
    assert window.total == 12
    assert window.skipped == 1

    assert [
             %{n: 1, kind: "input", text: "Fix the bug.", at: "2026-12-16T15:01:35.701Z"},
             %{n: 2, kind: "said", text: "Looking at it."},
             %{n: 3, kind: "tool_call", tool: "shell", text: "command: ls\ndescription: List"},
             %{n: 4, kind: "tool_result", tool: "shell", call: 3, text: "a\nb"} = result,
             %{n: 5, kind: "tool_call", tool: "edit", text: "path: a"},
             %{
               n: 6,
               kind: "tool_result",
               tool: "edit",
               call: 5,
               error: true,
               text: "Nobody allowed this."
             },
             %{n: 7, kind: "tool_call", tool: "read"},
             %{n: 8, kind: "said", text: "Done."},
             %{n: 9, kind: "turn_ended", text: "The turn ended."},
             %{n: 10, kind: "compacted", text: "We fixed a bug."},
             %{n: 11, kind: "input", text: "Again."}
           ] = Enum.take(window.entries, 11)

    refute Map.has_key?(result, :error)
  end

  test "a failed turn says why, and the window pages" do
    window = Transcript.window(export(), after: 10, limit: 5)
    assert [%{n: 11, kind: "input"}, %{n: 12, kind: "turn_ended", text: text}] = window.entries
    assert text == "The turn failed: Free usage limit reached."
  end

  describe "reading through the command" do
    setup do
      dir = Path.join(System.tmp_dir!(), "joseph-opencode-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      command = Path.join(dir, "opencode")

      File.write!(command, """
      #!/bin/sh
      printf '%s\\n' "$@" > "#{dir}/args"
      cat "#{Path.expand(@fixture)}"
      """)

      File.chmod!(command, 0o755)
      Application.put_env(:joseph, OpenCode, command: command)

      on_exit(fn ->
        Application.delete_env(:joseph, OpenCode)
        File.rm_rf!(dir)
      end)

      %{dir: dir}
    end

    test "the session is exported by the ID the adapter chose, now or before the ID changed",
         %{dir: dir} do
      for native_id <- ~w(ses_joseph_abc ses_abc) do
        session = %Session{id: "abc", native_session_id: native_id}
        assert {:ok, %{total: 12, entries: entries}} = Transcript.read(session, limit: 2)
        assert length(entries) == 2

        assert File.read!(Path.join(dir, "args")) ==
                 "session\nexport\n#{native_id}\n--standalone\n"
      end
    end

    test "a session with no ID or another one is not read", %{dir: dir} do
      assert {:error, :not_started} = Transcript.read(%Session{id: "abc"}, [])

      assert {:error, :not_started} =
               Transcript.read(%Session{id: "abc", native_session_id: "ses_other"}, [])

      refute File.exists?(Path.join(dir, "args"))
    end
  end

  test "a call keeps its arguments as an object, for the masking" do
    input = %{"name" => "DB_PASS", "value" => "correcthorse"}

    messages = [
      %{
        "type" => "assistant",
        "content" => [
          %{
            "type" => "tool",
            "name" => "env",
            "state" => %{"status" => "running", "input" => input}
          }
        ]
      }
    ]

    window = Transcript.window(%{"messages" => messages}, limit: 100)
    assert [%{kind: "tool_call", arguments: ^input} = call] = window.entries
    assert [%{text: text}] = Joseph.Transcript.present([call])
    refute text =~ "correcthorse"
  end

  test "a tool part whose state or error is not an object does not break the reading" do
    tool = fn state ->
      %{
        "type" => "assistant",
        "content" => [%{"type" => "tool", "name" => "shell", "state" => state}]
      }
    end

    messages = [
      tool.("running"),
      tool.(%{"status" => "error", "input" => "ls", "error" => "It broke."}),
      tool.(%{"status" => "error", "error" => 42})
    ]

    window = Transcript.window(%{"messages" => messages}, limit: 100)

    assert [
             %{kind: "tool_call", tool: "shell", text: ""},
             %{kind: "tool_call", text: ~s("ls")},
             %{kind: "tool_result", error: true, text: "It broke."},
             %{kind: "tool_call"},
             %{kind: "tool_result", error: true, text: ""}
           ] = window.entries
  end
end
