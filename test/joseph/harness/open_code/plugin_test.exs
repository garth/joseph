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
  # With a number in a file `fails` beside it, that many signals fail
  # first, as when the server cannot be reached, and are not recorded.
  @cli """
  #!/bin/sh
  input=$(cat)
  here=$(dirname "$0")
  [ "$1" = signal ] && [ -f "$here/slow" ] && sleep 0.5
  if [ "$1" = signal ] && [ -s "$here/fails" ]; then
    n=$(cat "$here/fails")
    if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$here/fails"; exit 1; fi
  fi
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

    {decided, calls} =
      run(dir, constants, %{events: [], questions: questions, directory: "/srv/app"})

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
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "ls -la"},
               "partial" => true
             },
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "rm -rf x", "a" => 1},
               "partial" => true
             },
             %{
               "tool_name" => "edit",
               "cwd" => "/srv/app",
               "tool_input" => %{"path" => "/a", "diff" => "-x"}
             },
             %{
               "tool_name" => "external_directory",
               "cwd" => "/srv/app",
               "tool_input" => %{"paths" => ["/a", "/b"]}
             },
             %{
               "tool_name" => "webfetch",
               "cwd" => "/srv/app",
               "tool_input" => %{"url" => "https://example.org"}
             }
           ]
  end

  defp called(session, message, input) do
    %{
      "type" => "session.tool.called",
      "data" => %{
        "sessionID" => session,
        "assistantMessageID" => message,
        "id" => "call_0",
        "input" => input
      }
    }
  end

  defp ended(message) do
    %{
      "type" => "session.tool.success",
      "data" => %{"sessionID" => "ses_1", "assistantMessageID" => message, "id" => "call_0"}
    }
  end

  defp ask(session, message, resources, more \\ %{}) do
    Map.merge(
      %{
        "sessionID" => session,
        "action" => "shell",
        "resources" => resources,
        "effect" => "ask",
        "source" => %{"type" => "tool", "messageID" => message, "id" => "call_0"}
      },
      more
    )
  end

  # What the server is asked, for a worker of `/srv/app`.
  defp asked(dir, cli, script) do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: true,
      force_push_script: nil
    }

    {_decided, calls} =
      run(dir, constants, Map.merge(%{events: [], directory: "/srv/app"}, script))

    for "permission " <> rest <- calls, do: rest |> String.trim() |> Jason.decode!()
  end

  test "a question about a shell command carries the command that will run and its folder",
       %{dir: dir, cli: cli} do
    script = "cd /srv/site &&\n    make | tee log > /dev/null"
    parts = ["make", "tee log > /dev/null"]

    asked =
      asked(dir, cli, %{
        events: [
          called("ses_1", "msg_1", %{"command" => script, "timeout" => 5000}),
          # A subagent's session, in a folder of its own.
          called("ses_2", "msg_9", %{"command" => "sub | agent", "workdir" => "lib"}),
          called("ses_1", "msg_2", %{"command" => "make docs", "workdir" => "docs"})
        ],
        shells: [
          %{session: "ses_1", command: script, cwd: "/srv/app"},
          %{session: "ses_2", command: "sub | agent", cwd: "lib"},
          %{session: "ses_1", command: "make docs", cwd: "docs", change: %{cwd: "/srv/other"}}
        ],
        questions: [
          ask("ses_1", "msg_1", parts),
          ask("ses_2", "msg_9", ["sub", "agent"]),
          ask("ses_1", "msg_2", ["make docs"])
        ]
      })

    assert asked == [
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => script, "timeout" => 5000},
               "cwd" => "/srv/app",
               "whole" => true
             },
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "sub | agent"},
               "cwd" => "/srv/app/lib",
               "whole" => true
             },
             # A plugin changed the folder alone.
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "make docs"},
               "cwd" => "/srv/other",
               "requested_cwd" => "/srv/app/docs",
               "whole" => true
             }
           ]
  end

  test "a command that a plugin changed is shown as it will run, beside what was asked for",
       %{dir: dir, cli: cli} do
    assert [asked] =
             asked(dir, cli, %{
               events: [called("ses_1", "msg_1", %{"command" => "make check"})],
               shells: [
                 %{
                   session: "ses_1",
                   command: "make check",
                   cwd: "/srv/app",
                   change: %{command: "make check > out.txt", cwd: "/srv/app/sub"}
                 }
               ],
               questions: [ask("ses_1", "msg_1", ["make check > out.txt"])]
             })

    assert asked == %{
             "tool_name" => "shell",
             "tool_input" => %{"command" => "make check > out.txt"},
             "requested" => "make check",
             "cwd" => "/srv/app/sub",
             "requested_cwd" => "/srv/app",
             "whole" => true
           }
  end

  test "a command that cannot be traced is shown with what OpenCode checked, and is not called whole",
       %{dir: dir, cli: cli} do
    asked =
      asked(dir, cli, %{
        events: [
          called("ses_1", "msg_0", %{"command" => "echo earlier"}),
          ended("msg_0"),
          # The same id again, in a later message.
          called("ses_1", "msg_1", %{"command" => "make | tee log", "workdir" => "sub"})
        ],
        shells: [
          # Two that could be meant, in two folders, neither of which can
          # be traced to a call.
          %{session: "ses_1", command: "make | tee log # a", cwd: "/a"},
          %{session: "ses_1", command: "make | tee log # b", cwd: "/b"},
          # Another session's is never used.
          %{session: "ses_2", command: "echo earlier", cwd: "/c"}
        ],
        questions: [
          ask("ses_1", "msg_1", ["make", "tee log"]),
          # A call that has ended is not used: only its parts are to be had.
          ask("ses_1", "msg_0", ["echo earlier"])
        ]
      })

    assert asked == [
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "make | tee log", "workdir" => "sub"},
               "evaluated" => ["make", "tee log"]
             },
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => "echo earlier"},
               "partial" => true
             }
           ]
  end

  test "a question that belongs to no call never shows a command that is under way",
       %{dir: dir, cli: cli} do
    script = "echo 'git status' | sh -c 'make'"

    schedule = %{
      "sessionID" => "ses_1",
      "action" => "shell",
      "resources" => ["git status"],
      "effect" => "ask",
      "metadata" => %{"schedule" => "nightly", "run" => "git status", "unattended" => true}
    }

    asked =
      asked(dir, cli, %{
        events: [called("ses_1", "msg_1", %{"command" => script})],
        shells: [%{session: "ses_1", command: script, cwd: "/srv/app/other"}],
        questions: [schedule, ask("ses_1", "msg_1", ["echo 'git status'", "sh -c 'make'"])]
      })

    assert asked == [
             %{
               "tool_name" => "shell",
               "tool_input" => %{
                 "command" => "git status",
                 "schedule" => "nightly",
                 "run" => "git status",
                 "unattended" => true
               },
               "partial" => true
             },
             # The command itself still has its own question.
             %{
               "tool_name" => "shell",
               "tool_input" => %{"command" => script},
               "cwd" => "/srv/app/other",
               "requested_cwd" => "/srv/app",
               "whole" => true
             }
           ]
  end

  test "commands that run side by side are told apart, and one that ended is forgotten",
       %{dir: dir, cli: cli} do
    asked =
      asked(dir, cli, %{
        events: [
          called("ses_1", "msg_1", %{"command" => "make"}),
          called("ses_1", "msg_2", %{"command" => "make && make docs"})
        ],
        shells: [
          %{session: "ses_1", command: "make", cwd: "/srv/app"},
          %{session: "ses_1", command: "make && make docs", cwd: "/srv/app"}
        ],
        questions: [
          ask("ses_1", "msg_1", ["make"], %{"effect" => "allow"}),
          ask("ses_1", "msg_2", ["make", "make docs"]),
          # Both have had their answer, so there is nothing left to take.
          ask("ses_1", "msg_1", ["make"])
        ]
      })

    assert [
             %{"tool_input" => %{"command" => "make && make docs"}, "whole" => true},
             %{"tool_input" => %{"command" => "make"}, "evaluated" => ["make"]} = last
           ] = asked

    refute Map.has_key?(last, "whole")
  end

  test "what the tool told OpenCode is not replaced by the call's own input",
       %{dir: dir, cli: cli} do
    asked =
      asked(dir, cli, %{
        events: [
          called("ses_1", "msg_1", %{
            "command" => "make",
            "description" => "Build",
            "timeout" => 5
          })
        ],
        shells: [%{session: "ses_1", command: "make", cwd: "/srv/app"}],
        questions: [
          ask("ses_1", "msg_1", ["make"], %{
            "metadata" => %{"description" => "Removes the old build", "env" => "CI=1"}
          }),
          %{
            "action" => "edit",
            "resources" => ["a.txt"],
            "effect" => "ask",
            "metadata" => %{"path" => "b.txt"}
          }
        ]
      })

    assert [
             %{
               "tool_input" => %{
                 "command" => "make",
                 "description" => "Removes the old build",
                 "env" => "CI=1",
                 "timeout" => 5
               }
             },
             %{"tool_input" => %{"path" => "b.txt"}, "evaluated" => ["a.txt"]}
           ] = asked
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
      force_push_script: nil,
      tools: OpenCode.tool_names(:coordinator)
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

  test "a signal that could not be sent is tried again, and the next waits for it",
       %{dir: dir, cli: cli} do
    File.write!(Path.join(dir, "fails"), "2")

    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil,
      signal_retry: [50, 50, 50]
    }

    events = [event("session.execution.started", %{}), event("session.step.started", %{})]
    {[], calls} = run(dir, constants, %{events: events, questions: []})

    assert ["signal ready " <> _, "signal turn_started " <> _] = calls
  end

  test "a turn whose first step is slow to come is signalled as started all the same",
       %{dir: dir, cli: cli} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil,
      start_wait: 100
    }

    events = [event("session.execution.started", %{})]
    {[], calls} = run(dir, constants, %{events: events, questions: []})

    assert ["signal ready " <> _, "signal turn_started " <> _] = calls
  end

  test "a signal is tried until it goes through, however many tries that takes",
       %{dir: dir, cli: cli} do
    File.write!(Path.join(dir, "fails"), "6")

    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil,
      signal_retry: [20, 50]
    }

    events = [event("session.execution.started", %{}), event("session.execution.succeeded", %{})]
    {[], calls} = run(dir, constants, %{events: events, questions: []})

    assert ["signal ready " <> _, "signal turn_started " <> _, "signal turn_ended " <> _] = calls
    assert File.read!(Path.join(dir, "fails")) |> String.trim() == "0"
  end

  test "a tool call waits for signals the server cannot take only for a while",
       %{dir: dir, cli: cli} do
    File.write!(Path.join(dir, "fails"), "1000")

    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: nil,
      signal_retry: [50],
      signal_settle: 200
    }

    questions = [%{"action" => "read", "resources" => ["/a"], "effect" => "allow"}]

    {decided, calls} =
      run(dir, constants, %{events: [event("session.step.started", %{})], questions: questions})

    assert [%{"effect" => "allow"}] = decided
    assert calls == ["decided read"]
  end

  test "a turn's start names the model of its first step, not the last turn's",
       %{dir: dir, cli: cli} do
    old = %{"id" => "old-model", "providerID" => "x"}
    new = %{"id" => "new-model", "providerID" => "x", "variant" => "high"}

    events = [
      event("session.created", %{"model" => old}),
      event("session.execution.started", %{}),
      event("session.step.started", %{"model" => new}),
      event("session.step.started", %{"model" => new}),
      event("session.execution.succeeded", %{}),
      event("session.execution.started", %{}),
      event("session.execution.failed", %{"error" => %{"type" => "x", "message" => "No."}})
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
      for "signal " <> rest <- calls do
        [event, json] = String.split(rest, " ", parts: 2)
        {event, Jason.decode!(json) |> Map.take(["model", "effort"])}
      end

    used = %{"model" => "x/new-model", "effort" => "high"}

    assert signals == [
             {"ready", %{}},
             {"turn_started", used},
             {"turn_ended", used},
             {"turn_started", used},
             {"turn_failed", used}
           ]
  end

  test "a shell command is refused when the force-push check cannot run",
       %{dir: dir, cli: cli} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "worker",
      relay: false,
      force_push_script: Path.join(dir, "missing.sh")
    }

    questions = [
      %{
        "action" => "shell",
        "resources" => ["git push --force --no-verify"],
        "effect" => "allow"
      },
      %{"action" => "read", "resources" => ["/a"], "effect" => "allow"}
    ]

    {decided, _calls} = run(dir, constants, %{events: [], questions: questions})

    assert [%{"effect" => "deny", "message" => refusal}, %{"effect" => "allow"}] = decided
    assert refusal =~ "could not run"
  end

  test "Joseph's agent is refused a tool that only looks like a joseph one",
       %{dir: dir, cli: cli} do
    constants = %{
      cli: cli,
      session: "ses_1",
      role: "coordinator",
      relay: false,
      force_push_script: nil,
      tools: OpenCode.tool_names(:coordinator)
    }

    questions = [
      %{"action" => "joseph_start_task", "resources" => ["*"], "effect" => "allow"},
      %{"action" => "joseph_extra_shell", "resources" => ["*"], "effect" => "allow"}
    ]

    {decided, _calls} = run(dir, constants, %{events: [], questions: questions})

    assert [%{"effect" => "allow"}, %{"effect" => "deny"}] = decided
  end

  describe "the user's personal files" do
    setup %{dir: dir, cli: cli} do
      real = Joseph.Workspaces.Git.Dirs.real(dir)
      personal = Path.join(real, "home/.claude/CLAUDE.md")

      for name <- ~w(home/.claude/skills/mine project/skills/ours elsewhere/theirs),
          do: File.mkdir_p!(Path.join(real, name))

      File.write!(personal, "Mine.")
      File.write!(Path.join(real, "project/AGENTS.md"), "Ours.")

      constants = %{
        cli: cli,
        session: "ses_1",
        role: "worker",
        relay: false,
        tools: [],
        project: Path.join(real, "project"),
        personal: [personal, Path.join(real, "home/.claude/skills")]
      }

      %{real: real, personal: personal, constants: constants}
    end

    defp screened(dir, constants, script) do
      run(dir, constants, Map.merge(%{events: [], questions: []}, script))
      dir |> Path.join("screened") |> File.read!() |> Jason.decode!()
    end

    defp from(path, text), do: "Instructions from: #{path}\n#{text}"

    @left_out "(The Joseph server left out one of the user's personal files here.)"

    test "are cut from the instructions of every kind of request, and nothing else is",
         %{dir: dir, real: real, personal: personal, constants: constants} do
      ours = from("#{real}/project/AGENTS.md", "Ours.\n\nMore of ours.")
      # The file has changed since OpenCode read it.
      mine = from(personal, "Mine, as it was.\n\nMore of mine.")
      last = from("/run/instructions.md", "The server's.")
      files = Enum.join([ours, mine, last], "\n\n")
      # The last of the files, with another source's text after it.
      ends = Enum.join([ours, mine], "\n\n")

      requests =
        for kind <- ~w(context compaction generate title), text <- [files, ends] do
          sources = [%{key: "core/instructions", text: text}, %{key: "core/date", text: "Today."}]

          %{
            kind: kind,
            system: [
              %{type: "text", text: "You are an agent."},
              %{
                type: "text",
                text: text <> "\n\nToday.",
                metadata: %{experimental: %{instructions: sources}}
              }
            ],
            messages: [],
            options: %{copy: text <> "\n\nToday.", maxTokens: 5}
          }
        end

      %{"requests" => requests} = screened(dir, constants, %{requests: requests})

      for [first, second] <- Enum.chunk_every(requests, 2),
          {request, rest} <- [{first, [last, "Today."]}, {second, ["Today."]}] do
        kept = Enum.join([ours, @left_out | rest], "\n\n")
        assert [%{"text" => "You are an agent."}, %{"text" => ^kept}] = request["system"]
        assert request["options"] == %{"copy" => kept, "maxTokens" => 5}
      end
    end

    test "are cut from the news of changed instructions, and what the agent read is left alone",
         %{dir: dir, real: real, personal: personal, constants: constants} do
      ours = from("#{real}/project/AGENTS.md", "Ours.")
      mine = from(personal, "Mine.")
      diff = &"The instructions from #{&1} changed. Here's the diff:\n```diff\n-Old.\n+New.\n```"

      texts = %{
        "New instructions apply from:\n#{mine}\n\n#{ours}" =>
          "New instructions apply from:\n#{@left_out}\n\n#{ours}",
        "The instructions changed:\n#{mine}" => "The instructions changed:\n#{@left_out}",
        (diff.(personal) <> "\n\n" <> diff.("/srv/AGENTS.md") <> "\n\nToday.") =>
          @left_out <> "\n\n" <> diff.("/srv/AGENTS.md") <> "\n\nToday."
      }

      news =
        for {text, _} <- texts, do: %{role: "system", content: [%{type: "text", text: text}]}

      loaded = %{
        role: "user",
        content: [%{type: "text", text: mine}],
        metadata: %{instruction: %{paths: [personal]}}
      }

      read = %{role: "user", content: [%{type: "text", text: mine}]}
      request = %{kind: "context", system: [], messages: news ++ [loaded, read]}

      %{"requests" => [%{"messages" => messages}]} =
        screened(dir, constants, %{requests: [request]})

      assert for(%{"content" => [%{"text" => text}]} <- messages, do: text) ==
               Enum.map(texts, &elem(&1, 1)) ++ [@left_out, mine]
    end

    test "a link to one counts as the file", %{
      dir: dir,
      real: real,
      personal: personal,
      constants: constants
    } do
      link = Path.join(real, "project/link.md")
      File.ln_s!(personal, link)
      system = [%{type: "text", text: from(link, "Mine.")}]
      request = %{kind: "context", system: system, messages: []}

      assert %{"requests" => [%{"system" => [%{"text" => @left_out}]}]} =
               screened(dir, constants, %{requests: [request]})
    end

    test "and a project's skills that lead out of it are not offered",
         %{dir: dir, real: real, constants: constants} do
      for name <- ~w(home/.claude/skills/mine project/skills/ours elsewhere/theirs),
          do: File.write!(Path.join([real, name, "SKILL.md"]), "A skill.")

      File.ln_s!("../../home/.claude/skills/mine", Path.join(real, "project/skills/linked"))
      File.ln_s!("../../elsewhere/theirs", Path.join(real, "project/skills/outside"))
      File.ln_s!("ours", Path.join(real, "project/skills/again"))

      skills =
        for name <- ~w(home/.claude/skills/mine elsewhere/theirs project/skills/ours
                       project/skills/linked project/skills/outside project/skills/again
                       project/skills/gone),
            do: %{id: name, path: Path.join([real, name, "SKILL.md"])}

      skills = skills ++ [%{id: "built-in", path: "skill://built-in/SKILL.md"}]

      assert %{
               "skills" => ~w(elsewhere/theirs project/skills/ours project/skills/again built-in),
               "transforms" => 1
             } = screened(dir, constants, %{skills: skills})
    end
  end
end
