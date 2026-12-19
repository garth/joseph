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
      name = "mcp__claude_ai_AlbaTicket__get_ticket"
      assert %{tool: "get_ticket", via: "claude_ai_AlbaTicket"} = PermissionView.build(name, %{})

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
      assert [{:code, "Command", "mix test"}] =
               rows("local_shell", %{"command" => ["bash", "-lc", "mix test"]})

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
    test "summary is the tool and, for a tool with no layout, its fields' names" do
      assert {:ok, "Bash"} =
               PermissionView.summary("Bash", %{"command" => "git push", "timeout" => 5000})

      assert {:ok, "get_ticket"} = PermissionView.summary("mcp__a__get_ticket", %{})
      assert {:ok, "WebFetch"} = PermissionView.summary("WebFetch", %{"url" => "https://x.test"})

      assert {:ok, "get_ticket (ticket)"} =
               PermissionView.summary("mcp__a__get_ticket", %{"ticket" => "A-1"})

      # Names come in the generic layout's order, atoms as strings.
      assert {:ok, "connect (password, user)"} =
               PermissionView.summary("mcp__db__connect", %{user: "a", password: "x"})

      assert {:ok, "put (value)"} =
               PermissionView.summary("mcp__vault__put", Jason.encode!(%{"value" => "x"}))
    end

    test "summary never gives a value, and a name only when it is plainly a name" do
      secret = "Xq9hunter2tR7"

      for input <- [
            secret,
            "password=#{secret}",
            ["--password", secret],
            %{"value" => secret},
            %{"options" => %{"note" => "the password is #{secret}"}}
          ] do
        assert {:ok, line} = PermissionView.summary("mcp__db__connect", input)
        refute line =~ "hunter2"
      end

      assert {:ok, "Path permission needed"} =
               PermissionView.summary("Path permission needed", %{"message" => "cat #{secret}"})

      # A key the scanner calls a secret, one too long, and one with too
      # many digits are counted, not named.
      assert {:ok, "connect (user and 3 more)"} =
               PermissionView.summary("mcp__db__connect", %{
                 "AKIAZ7QW3RTY5UIOPLKJ" => 1,
                 String.duplicate("a", 33) => 1,
                 "k9f83a27b" => 1,
                 "user" => "a"
               })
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
    end

    test "a command or a file's content that is valid JSON is shown as written" do
      assert [{:code, "Command", "[1,2]"}] = rows("Bash", %{"command" => "[1,2]"})

      assert [{:path, "File path", "a.json"}, {:code, "Content", ~s({"a": 1})}] =
               rows("Write", %{"file_path" => "a.json", "content" => ~s({"a": 1})})
    end

    test "text has a line for each field" do
      text =
        PermissionView.text("Edit", %{
          "file_path" => "/a",
          "old_string" => "x",
          "new_string" => "y"
        })

      assert text =~ "File: /a"
      assert text =~ "- x"
      assert text =~ "+ y"
      refute text =~ "{"
    end
  end

  describe "the component" do
    test "draws rows, chips and folds long text" do
      html =
        render_component(&PermissionComponents.input/1,
          id: "p",
          tool_name: "Bash",
          tool_input: %{
            "command" => String.duplicate("echo hello\n", 12),
            "description" => "Say hi",
            "timeout" => 60_000
          }
        )

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, "#p-row-0-fold") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#p-row-1") |> Enum.count() == 1
      assert LazyHTML.text(LazyHTML.query(doc, "#p-meta")) =~ "Timeout"
      refute html =~ "&quot;command&quot;"
    end

    test "short text is not folded and a diff is coloured by line" do
      html =
        render_component(&PermissionComponents.input/1,
          id: "p",
          tool_name: "Edit",
          tool_input: %{"file_path" => "/a", "old_string" => "x", "new_string" => "y"}
        )

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, "details") |> Enum.count() == 0
      assert LazyHTML.query(doc, "#p-row-1 span[class*=\"bg-error\"]") |> Enum.count() == 1
      assert LazyHTML.query(doc, "#p-row-1 span[class*=\"bg-success\"]") |> Enum.count() == 1
    end
  end
end
