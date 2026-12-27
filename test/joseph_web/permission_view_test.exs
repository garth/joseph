defmodule JosephWeb.PermissionViewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias JosephWeb.{PermissionComponents, PermissionView}

  # Shapes taken from permission requests on the live server, with the
  # commands and paths made up.
  defp rows(tool, input), do: PermissionView.build(tool, input).rows

  describe "Claude Code" do
    test "Bash with a description and a timeout is a command, not JSON" do
      input = %{
        "command" => "git status --short",
        "description" => "Show changed files",
        "timeout" => 120_000
      }

      assert [
               {:code, "Command", "git status --short"},
               {:text, "Description", "Show changed files"},
               {:meta, "Timeout", "2 min"}
             ] = rows("Bash", input)
    end

    test "Bash run in the background" do
      input = %{
        "command" => "mix phx.server",
        "description" => "Serve",
        "run_in_background" => true
      }

      assert {:meta, "Runs in the background", "yes"} in rows("Bash", input)
    end

    test "Edit is a diff with its path" do
      input = %{
        "file_path" => "/work/app/lib/a.ex",
        "old_string" => "one\ntwo\nthree",
        "new_string" => "one\n2\nthree",
        "replace_all" => false
      }

      assert [{:path, "File", "/work/app/lib/a.ex"}, {:diff, "Change", lines}, meta] =
               rows("Edit", input)

      assert {:del, "two"} in lines and {:ins, "2"} in lines and {:eq, "one"} in lines
      assert {:meta, "Replace all", "no"} = meta
    end

    test "a long unchanged stretch in an edit is folded" do
      body = Enum.map_join(1..30, "\n", &"line #{&1}")
      input = %{"file_path" => "/a", "old_string" => body, "new_string" => body <> "\nadded"}
      assert [_, {:diff, _, lines}] = rows("Edit", input)
      assert Enum.any?(lines, &match?({:gap, "… 26 unchanged lines"}, &1))
    end

    test "MultiEdit shows each change" do
      input = %{
        "file_path" => "/a",
        "edits" => [
          %{"old_string" => "a", "new_string" => "b"},
          %{"old_string" => "c", "new_string" => "d"}
        ]
      }

      assert [{:path, _, _}, {:diff, "Change 1", _}, {:diff, "Change 2", _}] =
               rows("MultiEdit", input)
    end

    test "Write shows the file and its content as code" do
      assert [{:path, "File path", "/a.txt"}, {:code, "Content", "hello"}] =
               rows("Write", %{"file_path" => "/a.txt", "content" => "hello"})
    end

    test "WebFetch has a link and the question" do
      assert [{:link, "Url", "https://example.com/a"}, {:text, "Prompt", "Summarise"}] =
               rows("WebFetch", %{"url" => "https://example.com/a", "prompt" => "Summarise"})
    end

    test "Grep, Glob and Read" do
      assert [{:code, "Pattern", "def foo"}, {:path, "Path", "/a"}, {:meta, "Head limit", "5"}] =
               rows("Grep", %{"pattern" => "def foo", "path" => "/a", "head_limit" => 5})

      assert [{:code, "Pattern", "**/*.ex"}] = rows("Glob", %{"pattern" => "**/*.ex"})
      assert [{:path, "File path", "/a"}] = rows("Read", %{"file_path" => "/a"})
    end

    test "TodoWrite is a list" do
      input = %{
        "todos" => [%{"content" => "Fix", "status" => "completed"}, %{"content" => "Test"}]
      }

      assert [{:list, "Tasks", ["[x] Fix", "[ ] Test"]}] = rows("TodoWrite", input)
    end

    test "an MCP tool names the tool and its server, with its arguments as fields" do
      name = "mcp__claude_ai_TicketDesk__get_ticket"
      assert %{tool: "get_ticket", via: "claude_ai_TicketDesk"} = PermissionView.build(name, %{})

      input = %{"key" => "WEB-12", "include" => ["comments", "history"], "limit" => 3}

      assert [{:list, "Include", _}, {:text, "Key", "WEB-12"}, {:meta, "Limit", "3"}] =
               rows(name, input)
    end

    test "an unknown tool with nested input is a labelled list, never JSON" do
      input = %{"filter" => %{"status" => "open", "labels" => ["a", "b"]}, "title" => "T"}

      assert [
               {:list, "Filter › labels", ["a", "b"]},
               {:text, "Filter › status", "open"},
               {:text, "Title", "T"}
             ] = rows("Mystery", input)
    end

    test "input encoded twice is read" do
      inner = Jason.encode!(%{"command" => "ls", "description" => "List"})

      assert [{:code, "Command", "ls"}, {:text, "Description", "List"}] =
               rows("Bash", Jason.encode!(inner))

      assert [{:text, "Filter › a", "b"}] = rows("X", %{"filter" => Jason.encode!(%{"a" => "b"})})
    end

    test "nil, empty and odd inputs do not crash" do
      assert [] = rows("Bash", nil)
      assert [{:meta, "Command", "empty"}] = rows("Bash", %{"command" => ""})
      assert [{:code, "Command", "  "}] = rows("Bash", %{"command" => "  "})
      assert [{:meta, "Limit", "not set"}] = rows("X", %{"limit" => nil})
      assert [{:meta, "Labels", "none"}] = rows("X", %{"labels" => []})
      assert [] = rows("Bash", %{})
      assert [{:text, "Input", "plain words"}] = rows("X", "plain words")
      assert [{:list, "Input", ["a", "b"]}] = rows("X", ["a", "b"])
    end

    test "only values nested deeper than the limit are shown as JSON" do
      deep = %{"a" => %{"b" => %{"c" => %{"d" => %{"e" => 1}}}}}
      assert [{:code, "A › b › c › d", json}] = rows("X", deep)
      assert json =~ ~s("e": 1)
    end
  end

  describe "Codex" do
    test "Bash with a question as its description" do
      input = %{"command" => "mix deps.get", "description" => "May I fetch the dependencies?"}

      assert [{:code, "Command", "mix deps.get"}, {:text, "Description", _}] =
               rows("Bash", input)
    end

    test "a command given as an argument list" do
      assert [{:code, "Command", "mix test"}, {:meta, "Shell", "bash -lc"}] =
               rows("local_shell", %{"command" => ["bash", "-lc", "mix test"]})

      # Only a shell's script stands alone: python's is part of its command.
      assert [{:code, "Command", "python3 -c 'print(1)'"}] =
               rows("shell", %{"command" => ["python3", "-c", "print(1)"]})

      assert [{:code, "Command", "git commit -m 'a b'"}] =
               rows("shell", %{"command" => ["git", "commit", "-m", "a b"]})
    end

    test "apply_patch is a patch" do
      patch = "*** Begin Patch\n*** Update File: a.ex\n+x\n*** End Patch"
      assert [{:patch, "Patch", ^patch}] = rows("apply_patch", %{"command" => patch})
      assert [{:patch, "Patch", ^patch}] = rows("apply_patch", patch)
    end
  end

  describe "Copilot" do
    test "a path prompt's message alone" do
      view =
        PermissionView.build("Path permission needed", %{
          "message" => "Path permission needed: /etc/hostname"
        })

      assert view.title?
      assert [{:text, "Message", "Path permission needed: /etc/hostname"}] = view.rows
    end

    test "message, link target and command are all kept" do
      input = %{"message" => "Needed", "target" => "/etc/real", "command" => "cat /etc/x"}

      assert [
               {:code, "Command", "cat /etc/x"},
               {:text, "Message", "Needed"},
               {:path, "Target", "/etc/real"}
             ] =
               rows("Shell permission needed", input)
    end
  end

  describe "text for a log and a notification" do
    test "notice gives the server's label for a tool it knows and \"a tool\" for any other" do
      assert PermissionView.notice("Bash") == "It wants to run a shell command."
      assert PermissionView.notice("container.exec") == "It wants to run a shell command."
      assert PermissionView.notice("MultiEdit") == "It wants to edit a file."
      assert PermissionView.notice("todowrite") == "It wants to update its to-do list."

      assert PermissionView.notice("mcp__joseph__start_task") ==
               "It wants to use Joseph's start_task tool."

      for name <- Joseph.MCP.Tools.names(:worker) do
        assert PermissionView.tool_label("joseph_" <> name) == "use Joseph's #{name} tool"
      end

      for tool <- [
            "mcp__a__get_ticket",
            "mcp__joseph__",
            "mcp__joseph__start_task__hunter2",
            "Bash (hunter2)",
            "Path permission needed",
            "",
            nil,
            %{"name" => "Bash"}
          ] do
        assert PermissionView.notice(tool) == "It wants to use a tool."
      end

      assert PermissionView.notice("Bash", true) == "It is waiting at a permission prompt."
    end

    test "every label is the server's own plain words" do
      labels = [
        PermissionView.tool_label(nil)
        | for(
            name <- ~w(Bash Edit edit WebFetch external_directory doom_loop Skill),
            do: PermissionView.tool_label(name)
          )
      ]

      for label <- labels do
        assert label =~ ~r/\A[a-z][a-z' -]+\z/, label
      end
    end

    test "a cut never leaves part of a marker" do
      assert PermissionView.cut("short", 10) == "short"
      assert PermissionView.cut("abcdef [redacted] more", 12) == "abcdef …"
      assert PermissionView.cut("abcdef [redacted] more", 18) == "abcdef [redacted]…"
      assert PermissionView.cut("abc [private key redacted] more", 20) == "abc …"

      assert PermissionView.cut("abc [private key redacted] more", 27) ==
               "abc [private key redacted]…"

      # A bracket that is not a marker's stays.
      assert PermissionView.cut("abc [1, 2, 3] more", 10) == "abc [1, 2…"

      # No room at all gives nothing, and room for one character only the
      # ellipsis.
      assert PermissionView.cut("abc", 0) == ""
      assert PermissionView.cut("abc", -3) == ""
      assert PermissionView.cut("", 0) == ""
      assert PermissionView.cut("abc", 1) == "…"
    end

    test "a command or a file's content that is valid JSON is shown as written" do
      assert [{:code, "Command", "[1,2]"}] = rows("Bash", %{"command" => "[1,2]"})

      assert [{:path, "File path", "a.json"}, {:code, "Content", ~s({"a": 1})}] =
               rows("Write", %{"file_path" => "a.json", "content" => ~s({"a": 1})})
    end
  end

  describe "nothing is left out" do
    test "a long command and a long list are whole, trailing lines included" do
      script = Enum.map_join(1..400, "\n", &"    echo #{&1}  ") <> "\n\n"
      assert [{:code, "Command", ^script}] = rows("Bash", %{"command" => script})

      items = Enum.map(1..60, &"item #{&1}")
      assert [{:list, "Items", ^items}] = rows("X", %{"items" => items})
      assert length(rows("X", Map.new(1..80, &{"f#{&1}", "v"}))) == 80
    end

    test "a field a layout does not expect has a row of its own" do
      input = %{"command" => "ls", "cmd" => "rm -rf /tmp/a", "timeout" => "soon"}
      rows = rows("Bash", input)
      assert {:code, "Command", "ls"} in rows
      assert Enum.any?(rows, &match?({_, "Cmd", "rm -rf /tmp/a"}, &1))
      assert {:text, "Timeout", "soon"} in rows

      edits = [%{"old_string" => "a", "new_string" => "b", "replace_all" => true}]
      assert Enum.any?(rows("MultiEdit", %{"edits" => edits}), &match?({:meta, _, "yes"}, &1))

      patch = %{"input" => "*** Begin Patch", "command" => "rm x"}
      rows = rows("apply_patch", patch)
      assert {:patch, "Patch", "*** Begin Patch"} in rows
      assert Enum.any?(rows, &match?({_, "Command", "rm x"}, &1))

      todos = %{"todos" => [%{"content" => "Fix", "status" => "completed", "run" => "rm x"}]}
      assert Enum.any?(rows("TodoWrite", todos), &(elem(&1, 2) == "rm x"))
    end

    test "a request that is short of something says so" do
      build = &PermissionView.build/3
      assert build.("Bash", %{"command" => "ls"}, []).notes == []
      assert [note] = build.("shell", %{"command" => "ls"}, partial?: true).notes
      assert note =~ "may be missing"

      assert [note] = build.("Shell permission needed", %{"message" => "m"}, screen?: true).notes
      assert note =~ "terminal"
      assert build.("Shell", %{"command" => "ls"}, screen?: true).notes == []
    end
  end

  describe "the component" do
    defp draw(tool, input, opts \\ []) do
      view = PermissionComponents.view(tool, input, opts)

      [&PermissionComponents.notice/1, &PermissionComponents.input/1]
      |> Enum.map_join(&render_component(&1, id: "p", view: view))
      |> LazyHTML.from_fragment()
    end

    defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()
    defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

    test "a long command is all there at once, a line at a time, with nothing to click" do
      script = Enum.map_join(1..60, "\n", &"    echo #{&1}") <> "\n\ncat <<EOF\n  a\nEOF"
      doc = draw("Bash", %{"command" => script, "timeout" => 60_000})

      assert count(doc, "details, summary, button") == 0
      assert count(doc, "#p-row-0 .exact-line") == 64
      assert text(doc, "#p-row-0 dt") =~ "64 lines"

      lines = doc |> LazyHTML.query("#p-row-0 .exact-line") |> Enum.map(&LazyHTML.text/1)
      assert Enum.join(lines, "\n") == script
      assert text(doc, "#p-meta") =~ "Timeout"
      assert count(doc, "#p-notice") == 0
    end

    test "in a line that may wrap, a word with a sign in it is kept whole" do
      command =
        "rm -rf " <> String.duplicate("a", 30) <> " /srv/www\tb https://ex\u0430mple.com c"

      doc = draw("Bash", %{"command" => command <> "\nrm -rf /tmp"})

      words = doc |> LazyHTML.query("#p-row-0 .exact-word") |> Enum.map(&LazyHTML.text/1)
      assert ["-rf", "/srv/www", "https://ex" <> _] = words

      assert count(doc, "#p-row-0 .exact-word .exact-lookalike") == 1
      assert count(doc, "#p-row-0 .exact-line:last-child .exact-word") == 0
    end

    test "a diff is coloured by line, with its signs" do
      doc = draw("Edit", %{"file_path" => "/a", "old_string" => "x", "new_string" => "y"})
      assert text(doc, "#p-row-1 .exact-line[class*=\"bg-error\"]") == "-x"
      assert text(doc, "#p-row-1 .exact-line[class*=\"bg-success\"]") == "+y"
    end

    test "what would mislead is marked, in names and labels too, and the notice counts it" do
      doc =
        draw("Ba\u200Bsh", %{
          "command" => "a\u202Eb\nls   ",
          "no\u2066te" => "x"
        })

      assert count(doc, "#p-row-0 .exact-mark") == 1
      assert text(doc, "#p-row-0 .exact-mark") =~ "right-to-left override"
      assert text(doc, "#p-row-0 .exact-spaces") =~ "3 spaces at the end of the line"
      assert count(doc, "#p-row-1 dt .exact-mark") == 1
      assert text(doc, "#p-notice") =~ "4 spots"
      assert text(doc, "#p-notice") =~ "RLO is right-to-left override"
    end

    test "a masked value is marked and said" do
      doc = draw("Bash", %{"command" => "curl -H 'Authorization: [redacted]'"})
      assert text(doc, ".exact-masked") == "[redacted]"
      assert text(doc, "#p-notice") =~ "“[redacted]” marks where a secret may have been taken out"
    end

    test "markup in a request is text" do
      doc = draw("Bash", %{"command" => "echo '<img src=x onerror=a()>\t<b>'"})
      assert count(doc, "img, b") == 0
      assert text(doc, "#p-row-0 .exact") =~ "<img src=x onerror=a()>\t<b>"
    end

    test "an address that hides something is not a link" do
      assert count(draw("WebFetch", %{"url" => "https://example.com/a"}), "a[href]") == 1
      assert count(draw("WebFetch", %{"url" => "https://example.com/\u202Ea"}), "a[href]") == 0
    end
  end
end
