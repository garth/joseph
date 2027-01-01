defmodule Joseph.Harness.OpenCode.PluginTest do
  # Runs the plugin OpenCode loads under node, with a stand-in for its
  # plugin context and for the joseph command.
  use ExUnit.Case, async: true

  alias Joseph.Harness.{Copilot, OpenCode}

  if System.find_executable("node") == nil do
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

  # A `message` in the constants, `nil` included, is written where a launch
  # writes its first message.
  defp run(dir, constants, script) do
    first = Path.join(dir, "first-message")
    {message, constants} = Map.pop(constants, :message, :none)
    if message != :none, do: File.write!(first, message || "")
    constants = Map.put(constants, :first, first)
    plugin = Path.join(dir, "index.mjs")
    File.write!(plugin, OpenCode.plugin_source(constants))
    script_file = Path.join(dir, "script.json")
    File.write!(script_file, Jason.encode!(script))
    driver = Path.expand("test/support/fixtures/open_code/plugin_driver.mjs")

    {output, 0} = System.cmd(System.find_executable("node"), [driver, plugin, script_file])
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
      # What the session was made with is not what ran.
      event("session.created", %{"model" => %{"id" => "free", "providerID" => "opencode"}}),
      event("session.execution.started", %{}),
      event("session.step.started", %{"model" => model}),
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

  # The model a request goes to. `lists` and the rest are in the driver's
  # own notes.
  describe "the model" do
    @free %{"providerID" => "opencode", "id" => "free"}
    @mine %{"providerID" => "mine", "id" => "m", "variants" => [%{"id" => "high"}]}
    @other %{"providerID" => "mine", "id" => "other"}
    @m Map.take(@mine, ["providerID", "id"])

    defp constants(cli, more) do
      Map.merge(
        %{
          cli: cli,
          launch: "launch-1",
          session: "ses_1",
          role: "worker",
          relay: false,
          force_push_script: nil,
          model: @m,
          message: nil,
          resumed: false,
          model_load: 1000,
          model_settled: 200
        },
        more
      )
    end

    defp noted(calls, what) do
      for line <- calls, String.starts_with?(line, what <> " ") do
        line |> String.replace_prefix(what <> " ", "") |> Jason.decode!()
      end
    end

    defp failure(calls) do
      assert ["ready", "turn_started", "turn_failed"] =
               for("signal " <> rest <- calls, do: rest |> String.split(" ") |> hd())

      calls |> noted("signal turn_failed") |> hd()
    end

    test "a message typed in the terminal waits for its model, and the session is put on it",
         %{dir: dir, cli: cli} do
      opencode = %{
        lists: [%{models: [@free]}, %{after: 400, models: [@free, @mine]}],
        sessions: %{ses_1: %{model: @free}}
      }

      {[], calls} = run(dir, constants(cli, %{}), %{prompts: ["ses_1"], opencode: opencode})

      assert noted(calls, "switched") == [%{"sessionID" => "ses_1", "model" => @m}]
      assert noted(calls, "submitted") == [%{"sessionID" => "ses_1", "model" => @m}]
    end

    # Both parts of the plugin have a hook for a message.
    test "a message is put on its model and the user's personal files are left out as well",
         %{dir: dir, cli: cli} do
      personal = Path.join(dir, "home/.claude")
      mine = "Always answer me in Welsh."
      File.mkdir_p!(personal)
      File.write!(Path.join(personal, "CLAUDE.md"), mine)
      rules = "Instructions from: #{personal}/CLAUDE.md\n#{mine}"

      script = %{
        prompts: ["ses_1", "ses_1"],
        resolves: [%{sessionID: "ses_1", kind: "title", model: @free}],
        skills: [
          %{id: "mine", path: Path.join(personal, "skills/mine/SKILL.md")},
          %{id: "ours", path: Path.join(dir, "project/skills/ours/SKILL.md")}
        ],
        requests:
          for(
            kind <- ~w(context title),
            do: %{kind: kind, system: [%{type: "text", text: rules}], messages: []}
          ),
        opencode: %{
          lists: [%{models: [@free]}, %{after: 400, models: [@free, @mine]}],
          sessions: %{ses_1: %{model: @free}}
        }
      }

      personal = [Path.join(personal, "CLAUDE.md"), Path.join(personal, "skills")]
      {[], calls} = run(dir, constants(cli, %{personal: personal}), script)

      assert noted(calls, "switched") == [%{"sessionID" => "ses_1", "model" => @m}]
      assert [%{"model" => @m}] = noted(calls, "resolved")
      assert noted(calls, "offered") == [["ours"]]

      assert [context, title] = noted(calls, "sent")

      for %{"system" => [%{"text" => text}]} <- [context, title] do
        assert text =~ "The Joseph server left out text here"
        refute text =~ "Welsh"
      end
    end

    test "the title agent, and each agent with a model of its own, is given the chosen model",
         %{dir: dir, cli: cli} do
      auto = %{"providerID" => "github-copilot", "id" => "auto"}

      opencode = %{
        lists: [%{models: [@mine]}],
        sessions: %{ses_1: %{model: @m}},
        agents: [
          %{id: "build"},
          %{id: "title"},
          %{id: "compaction", model: auto},
          %{id: "explore", model: auto}
        ]
      }

      for model <- [@m, nil] do
        File.rm(Path.join(dir, "calls"))
        script = %{prompts: ["ses_1", "ses_1"], opencode: opencode}
        {[], calls} = run(dir, constants(cli, %{model: model}), script)

        assert noted(calls, "agent") ==
                 for(id <- ~w(title compaction explore), do: %{"id" => id, "model" => @m})
      end
    end

    test "the model Copilot picks for `auto` is left, and used for the session's other requests",
         %{dir: dir, cli: cli} do
      auto = %{"providerID" => "github-copilot", "id" => "auto"}
      picked = %{"providerID" => "github-copilot", "id" => "picked"}
      small = %{"providerID" => "github-copilot", "id" => "small"}

      resolves = [
        %{sessionID: "ses_1", kind: "compaction", model: small},
        %{sessionID: "ses_1", kind: "primary", model: picked},
        %{sessionID: "ses_1", kind: "compaction", model: small},
        %{sessionID: "ses_child", kind: "primary", model: @free}
      ]

      opencode = %{
        lists: [%{models: [auto]}],
        sessions: %{ses_1: %{model: auto}},
        agents: [%{id: "title"}]
      }

      script = %{prompts: ["ses_1"], resolves: resolves, opencode: opencode}

      {[], calls} = run(dir, constants(cli, %{model: auto}), script)

      assert noted(calls, "agent") == []
      assert Enum.map(noted(calls, "resolved"), & &1["model"]) == [auto, picked, picked, auto]
    end

    test "every kind of request, a subagent's too, goes to the chosen model and effort",
         %{dir: dir, cli: cli} do
      resolves = [
        %{sessionID: "ses_1", kind: "primary", model: @free},
        %{sessionID: "ses_1", kind: "title", model: @other},
        %{sessionID: "ses_1", kind: "compaction", model: @other},
        %{sessionID: "ses_child", kind: "primary", model: @free}
      ]

      high = Map.put(@m, "variant", "high")
      opencode = %{lists: [%{models: [@free, @mine, @other]}]}

      {[], calls} =
        run(dir, constants(cli, %{model: high}), %{resolves: resolves, opencode: opencode})

      assert Enum.map(noted(calls, "resolved"), & &1["model"]) == [high, @m, high, high]
    end

    test "an effort the model does not have is left out", %{dir: dir, cli: cli} do
      script = %{
        resolves: [%{sessionID: "ses_1", kind: "primary", model: @free}],
        opencode: %{lists: [%{models: [@mine]}]}
      }

      {[], calls} = run(dir, constants(cli, %{model: Map.put(@m, "variant", "max")}), script)
      assert [%{"model" => @m}] = noted(calls, "resolved")
    end

    test "a model OpenCode does not have is asked for all the same, so that the turn fails",
         %{dir: dir, cli: cli} do
      script = %{
        prompts: ["ses_1"],
        resolves: [%{sessionID: "ses_1", kind: "primary", model: @free}],
        opencode: %{lists: [%{models: [@free]}], sessions: %{ses_1: %{model: @free}}},
        events: [
          event("session.execution.started", %{}),
          event("session.execution.failed", %{
            "error" => %{"type" => "provider.no-route", "message" => "Model unavailable: mine/m"}
          })
        ]
      }

      {[], calls} = run(dir, constants(cli, %{}), script)

      assert [%{"model" => @m}] = noted(calls, "submitted")
      assert [%{"model" => @m}] = noted(calls, "resolved")
      assert %{"message" => message} = failure(calls)
      assert message =~ "OpenCode does not offer mine/m, the model chosen for this"
      assert message =~ "nothing was sent, and no other model was used"
    end

    test "a brief is sent to a new session once its model is there, and only once",
         %{dir: dir, cli: cli} do
      opencode = %{
        lists: [%{models: [@free]}, %{after: 400, models: [@free, @mine]}],
        reload: true
      }

      {[], calls} = run(dir, constants(cli, %{message: "Do it."}), %{opencode: opencode})

      assert noted(calls, "created") == ["ses_1"]

      assert noted(calls, "prompt") == [
               %{"sessionID" => "ses_1", "text" => "Do it.", "model" => @m}
             ]

      assert noted(calls, "signal turn_failed") == []
      refute File.exists?(Path.join(dir, "first-message"))
    end

    # The file with the message is what keeps the server from typing.
    test "the first message's file is there until OpenCode has the message",
         %{dir: dir, cli: cli} do
      first = Path.join(dir, "first-message")
      opencode = %{lists: [%{models: [@free]}, %{after: 1200, models: [@mine]}]}
      constants = constants(cli, %{message: "Do it.", model_load: 5000})
      running = Task.async(fn -> run(dir, constants, %{opencode: opencode}) end)

      sent? = fn ->
        case File.read(Path.join(dir, "calls")) do
          {:ok, calls} -> calls =~ ~r/^prompt /m
          _ -> false
        end
      end

      until = fn until, done? -> done?.() || (Process.sleep(5) && until.(until, done?)) end
      until.(until, fn -> File.exists?(Path.join(dir, "calls")) end)
      assert File.exists?(first)
      until.(until, fn -> not File.exists?(first) end)
      assert sent?.()
      Task.await(running)
    end

    test "a launch with no message makes the session and sends nothing", %{dir: dir, cli: cli} do
      {[], calls} = run(dir, constants(cli, %{}), %{opencode: %{lists: [%{models: [@mine]}]}})

      assert noted(calls, "created") == ["ses_1"]
      assert noted(calls, "prompt") == []
      assert noted(calls, "signal turn_failed") == []
      refute File.exists?(Path.join(dir, "first-message"))
    end

    test "an OpenCode started again with the same files sends nothing, and keeps the session's model",
         %{dir: dir, cli: cli} do
      constants = constants(cli, %{message: "Do it.", model: nil})
      {[], calls} = run(dir, constants, %{opencode: %{lists: [%{models: [@mine]}]}})
      assert [%{"text" => "Do it.", "model" => @m}] = noted(calls, "prompt")

      File.rm!(Path.join(dir, "calls"))

      script = %{
        prompts: ["ses_1"],
        opencode: %{lists: [%{models: [@other, @mine]}], sessions: %{ses_1: %{model: @m}}}
      }

      {[], calls} = run(dir, Map.delete(constants, :message), script)
      assert noted(calls, "prompt") == []
      assert [%{"model" => @m}] = noted(calls, "submitted")
    end

    # The session is there all the same, for the terminal UI to show and for
    # the messages that follow.
    test "a brief is not sent without its model, which is reported once", %{dir: dir, cli: cli} do
      for {model, said} <- [
            {@m, "OpenCode does not offer mine/m"},
            {nil, "OpenCode has no model to run this on"}
          ] do
        File.rm(Path.join(dir, "calls"))
        constants = constants(cli, %{message: "Do it.", model: model, model_load: 200})
        {[], calls} = run(dir, constants, %{opencode: %{lists: [], reload: true}})

        assert noted(calls, "created") == ["ses_1"]
        assert noted(calls, "prompt") == []

        assert %{"error" => "provider.no-route", "message" => message} =
                 calls |> Enum.uniq() |> failure()

        assert length(noted(calls, "signal turn_failed")) == 1
        assert message =~ said
        refute File.exists?(Path.join(dir, "first-message"))
      end
    end

    test "a first message is reported when OpenCode cannot list its models",
         %{dir: dir, cli: cli} do
      for {model, resumed} <- [{@m, false}, {@m, true}, {nil, false}, {nil, true}] do
        File.rm(Path.join(dir, "calls"))
        opencode = %{unlisted: "Not today.", sessions: %{ses_1: %{model: @m}}}
        constants = constants(cli, %{message: "Do it.", model: model, resumed: resumed})
        {[], calls} = run(dir, constants, %{opencode: opencode})

        assert noted(calls, "prompt") == []
        assert %{"error" => "unknown", "message" => message} = failure(calls)
        assert message =~ "nothing was sent to a model"
        assert message =~ "Not today."
        refute File.exists?(Path.join(dir, "first-message"))
      end
    end

    test "no other model is taken for a session that cannot be read, which is reported once",
         %{dir: dir, cli: cli} do
      for resumed <- [false, true] do
        File.rm(Path.join(dir, "calls"))

        opencode = %{
          lists: [%{models: [@other, @mine]}],
          sessions: %{ses_1: %{model: @m}},
          unread: "Not now."
        }

        constants = constants(cli, %{message: "More.", model: nil, resumed: resumed})
        {[], calls} = run(dir, constants, %{opencode: opencode})

        assert noted(calls, "prompt") == []
        assert noted(calls, "switched") == []
        assert %{"error" => "unknown", "message" => message} = failure(calls)
        assert message =~ "nothing was sent to a model"
        assert message =~ "Not now."
        refute File.exists?(Path.join(dir, "first-message"))
      end
    end

    # A turn goes on after OpenCode loads the plugin again, and no message
    # comes before the next summary.
    test "the agents have the session's model again when a turn goes on after a reload",
         %{dir: dir, cli: cli} do
      auto = %{"providerID" => "github-copilot", "id" => "auto"}

      script = %{
        resolves: [%{sessionID: "ses_1", kind: "primary", model: @m}],
        opencode: %{
          lists: [%{models: [@mine]}],
          agents: [%{id: "build"}, %{id: "compaction", model: auto}],
          sessions: %{ses_1: %{model: @m}},
          reload: true
        }
      }

      constants = Map.delete(constants(cli, %{}), :message)
      {[], calls} = run(dir, constants, script)
      assert [%{"id" => "compaction", "model" => @m} | _] = noted(calls, "agent")
    end

    test "with no model named, the default in OpenCode's settings is taken",
         %{dir: dir, cli: cli} do
      resolves = [%{sessionID: "ses_1", kind: "primary", model: @free}]
      constants = constants(cli, %{model: nil})
      opencode = %{lists: [%{models: [@mine, @other]}]}
      setting = %{"providerID" => "mine", "modelID" => "other"}
      agent = %{"id" => "build", "model" => Map.put(@m, "variant", "high")}
      plan = %{"id" => "plan", "model" => @m}

      for {more, model} <- [
            {%{}, @m},
            {%{setting: setting}, @other},
            {%{setting: setting, agents: [agent]}, agent["model"]},
            # The agent of the session, or else the one OpenCode lists first.
            {%{setting: setting, agents: [plan, agent]}, @m},
            {%{
               setting: setting,
               agents: [plan, agent],
               sessions: %{ses_1: %{agent: "build"}}
             }, agent["model"]},
            # One that is not to be had is kept, and so fails.
            {%{setting: %{"providerID" => "opencode", "modelID" => "free"}}, @free}
          ] do
        File.rm(Path.join(dir, "calls"))

        {[], calls} =
          run(dir, constants, %{resolves: resolves, opencode: Map.merge(opencode, more)})

        assert [%{"model" => ^model}] = noted(calls, "resolved")
      end
    end

    test "a message to a resumed session is sent once its model is there, and only once",
         %{dir: dir, cli: cli} do
      opencode = %{
        lists: [%{models: [@free]}, %{after: 400, models: [@free, @mine]}],
        sessions: %{ses_1: %{model: @free}},
        reload: true
      }

      constants = constants(cli, %{message: "More.", resumed: true})
      {[], calls} = run(dir, constants, %{opencode: opencode})

      assert noted(calls, "prompt") == [
               %{"sessionID" => "ses_1", "text" => "More.", "model" => @m}
             ]

      assert noted(calls, "signal turn_failed") == []
    end

    test "with no model named, a resumed session keeps the model it had",
         %{dir: dir, cli: cli} do
      constants = constants(cli, %{message: "More.", resumed: true, model: nil})
      sessions = %{ses_1: %{model: @m}}

      # It is waited for, even when the list has not changed for a while.
      late = [%{models: [@other]}, %{after: 600, models: [@other, @mine]}]
      {[], calls} = run(dir, constants, %{opencode: %{lists: late, sessions: sessions}})
      assert [%{"text" => "More.", "model" => @m}] = noted(calls, "prompt")

      # Without it, nothing is sent.
      File.rm!(Path.join(dir, "calls"))
      gone = %{lists: [%{models: [@other]}], sessions: sessions}
      {[], calls} = run(dir, constants, %{opencode: gone})
      assert noted(calls, "prompt") == []
      assert %{"error" => "provider.no-route", "message" => message} = failure(calls)
      assert message =~ "OpenCode does not offer mine/m, the model this session has used so far"
    end

    test "a message to a resumed session is not sent without its model", %{dir: dir, cli: cli} do
      opencode = %{lists: [%{models: [@free]}], sessions: %{ses_1: %{model: @free}}}
      constants = constants(cli, %{message: "More.", resumed: true, model_load: 200})
      {[], calls} = run(dir, constants, %{opencode: opencode})

      assert noted(calls, "prompt") == []
      assert %{"error" => "provider.no-route", "message" => message} = failure(calls)
      assert message =~ "OpenCode does not offer mine/m"
    end

    test "a resumed session OpenCode no longer has is made again, and a refusal is reported",
         %{dir: dir, cli: cli} do
      constants = constants(cli, %{message: "More.", resumed: true})
      opencode = %{lists: [%{models: [@mine]}]}

      {[], calls} = run(dir, constants, %{opencode: opencode})
      assert noted(calls, "created") == ["ses_1"]
      assert [%{"text" => "More.", "model" => @m}] = noted(calls, "prompt")

      File.rm!(Path.join(dir, "calls"))
      {[], calls} = run(dir, constants, %{opencode: Map.put(opencode, :refuses, "Not now.")})
      assert %{"error" => "unknown", "message" => message} = failure(calls)
      assert message =~ "nothing was sent to a model"
      assert message =~ "Not now."
    end

    test "a step that names another model than the turn's start is signalled again",
         %{dir: dir, cli: cli} do
      script = %{
        events: [
          event("session.execution.started", %{}),
          event("session.text.ended", %{"text" => "…"}),
          event("session.step.started", %{"model" => @m})
        ]
      }

      {[], calls} = run(dir, constants(cli, %{start_wait: 5}), script)
      assert [%{} = first, %{"model" => "mine/m"}] = noted(calls, "signal turn_started")
      refute Map.has_key?(first, "model")
    end
  end
end
