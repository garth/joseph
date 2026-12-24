defmodule Joseph.Harness.Codex.TranscriptTest do
  # The lines follow what Codex 0.177 writes, cut down to the fields read.
  use ExUnit.Case

  alias Joseph.Harness.Codex
  alias Joseph.Harness.Codex.Transcript
  alias Joseph.Sessions.Session

  @thread "01a2636d-66c4-78a1-99e3-0319278bf627"
  @turn "01a2636d-8262-74e1-aefa-1355dc1f771c"

  setup do
    home = Path.join(System.tmp_dir!(), "joseph-codex-home-#{System.unique_integer([:positive])}")
    days = Path.join([home, "sessions", "2026", "12", "10"])
    File.mkdir_p!(days)
    Application.put_env(:joseph, Codex, home: home)

    on_exit(fn ->
      Application.delete_env(:joseph, Codex)
      File.rm_rf!(home)
    end)

    session = %Session{
      id: Ecto.UUID.generate(),
      harness: "codex",
      status: "running",
      native_session_id: @thread
    }

    %{
      home: home,
      rollout: Path.join(days, "rollout-2026-12-10T23-47-23-#{@thread}.jsonl"),
      session: session
    }
  end

  defp write(path, lines) do
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
  end

  defp event(payload),
    do: %{timestamp: "2026-12-11T04:47:34Z", type: "event_msg", payload: payload}

  defp turn(turn_id, context) do
    [
      event(%{type: "task_started", turn_id: turn_id}),
      %{type: "turn_context", payload: Map.put(context, :turn_id, turn_id)}
    ]
  end

  @conversation [
    %{type: "session_meta", payload: %{id: @thread}},
    %{
      type: "response_item",
      payload: %{
        type: "message",
        role: "developer",
        content: [%{type: "input_text", text: "Be a worker."}]
      }
    },
    %{
      type: "response_item",
      payload: %{
        type: "message",
        role: "user",
        content: [
          %{
            type: "input_text",
            text: "<environment_context>\n  <cwd>/w</cwd>\n</environment_context>"
          }
        ]
      }
    },
    %{
      type: "response_item",
      payload: %{
        type: "message",
        role: "user",
        content: [%{type: "input_text", text: "Run echo hi."}]
      }
    },
    %{type: "response_item", payload: %{type: "reasoning", summary: [], encrypted_content: "x"}},
    %{
      type: "response_item",
      payload: %{
        type: "custom_tool_call",
        call_id: "call_1",
        name: "exec",
        input: "const r = await tools.exec_command({cmd:\"echo hi\"});"
      }
    },
    %{
      type: "response_item",
      payload: %{
        type: "custom_tool_call_output",
        call_id: "call_1",
        output: [
          %{type: "input_text", text: "Script completed"},
          %{type: "input_text", text: "hi\n"}
        ]
      }
    },
    %{
      type: "response_item",
      payload: %{
        type: "function_call",
        call_id: "call_2",
        name: "mcp__joseph__complete_task",
        arguments: ~s({"outcome":"done"})
      }
    },
    %{
      type: "response_item",
      payload: %{type: "function_call_output", call_id: "call_2", output: "Task completed."}
    },
    %{
      type: "response_item",
      payload: %{
        type: "message",
        role: "assistant",
        content: [%{type: "output_text", text: "done"}]
      }
    },
    %{type: "event_msg", payload: %{type: "task_complete", turn_id: @turn, duration_ms: 3491}}
  ]

  test "reads what the agent was given, said and called, and leaves out Codex's own context",
       %{rollout: rollout, session: session} do
    write(rollout, @conversation)

    assert {:ok, %{entries: entries, total: 7, skipped: 0}} = Transcript.read(session)

    assert [
             %{n: 1, kind: "input", text: "Run echo hi."},
             %{n: 2, kind: "tool_call", tool: "exec", text: "const r = await" <> _},
             %{n: 3, kind: "tool_result", tool: "exec", call: 2, text: "Script completed\nhi\n"},
             %{
               n: 4,
               kind: "tool_call",
               tool: "mcp__joseph__complete_task",
               text: "outcome: done",
               # Decoded, for Joseph.Transcript.present/2, which masks them as data.
               arguments: %{"outcome" => "done"}
             },
             %{n: 5, kind: "tool_result", call: 4, text: "Task completed."},
             %{n: 6, kind: "said", text: "done"},
             %{n: 7, kind: "turn_ended", text: "The turn ended after 3 seconds."}
           ] = entries
  end

  test "a turn that failed says why", %{rollout: rollout, session: session} do
    write(rollout, [
      event(%{
        type: "task_complete",
        turn_id: @turn,
        error: %{
          message: "You've hit your usage limit.",
          codex_error_info: "usage_limit_exceeded"
        }
      })
    ])

    assert {:ok, %{entries: [%{kind: "turn_ended", text: text}]}} = Transcript.read(session)
    assert text == "The turn failed: You've hit your usage limit."
  end

  test "a session with no thread yet, and a thread with no rollout", %{session: session} do
    assert {:error, :not_started} =
             Transcript.read(%{session | native_session_id: "pending-" <> Ecto.UUID.generate()})

    assert {:error, :missing} = Transcript.read(session)
  end

  describe "signal/3" do
    test "a failed request is a failed turn once the rollout says the turn ended in an error",
         %{rollout: rollout, session: session} do
      data = %{"turn_id" => @turn, "status" => "failed", "error" => "Usage limit"}

      # Codex is still trying.
      write(rollout, turn(@turn, %{model: "gpt-5.6-luna"}))
      assert Codex.signal(session, "model_failed", data) == :ignore

      write(
        rollout,
        turn(@turn, %{model: "gpt-5.6-luna"}) ++
          [
            event(%{
              type: "task_complete",
              turn_id: @turn,
              error: %{
                message: "You've hit your usage limit.",
                codex_error_info: "usage_limit_exceeded"
              }
            })
          ]
      )

      assert {:ok, "turn_failed", failed} = Codex.signal(session, "model_failed", data)
      assert failed["error"] == "usage_limit_exceeded"
      assert failed["message"] == "You've hit your usage limit."

      assert Codex.turn_failure(session, failed) == %{
               error: "usage_limit_exceeded",
               message: "You've hit your usage limit."
             }

      # Once the session is no longer in a turn, it means nothing.
      assert Codex.signal(%{session | status: "idle"}, "model_failed", data) == :ignore
    end

    test "a turn that ended well, or an earlier turn, is no failure", %{
      rollout: rollout,
      session: session
    } do
      later = "01a2636d-9999-74e1-aefa-1355dc1f771c"

      write(
        rollout,
        turn(@turn, %{}) ++
          [event(%{type: "task_complete", turn_id: @turn, error: %{message: "boom"}})] ++
          turn(later, %{})
      )

      assert Codex.signal(session, "model_failed", %{"turn_id" => @turn}) == :ignore

      write(rollout, turn(@turn, %{}) ++ [event(%{type: "task_complete", turn_id: @turn})])
      assert Codex.signal(session, "model_failed", %{"turn_id" => @turn}) == :ignore
    end

    test "every other signal is taken as it comes", %{session: session} do
      assert Codex.signal(session, "turn_ended", %{"a" => 1}) == {:ok, "turn_ended", %{"a" => 1}}
    end
  end

  test "native_session_id/2 takes Codex's thread ID from a hook", %{session: session} do
    assert Codex.native_session_id(session, %{"session_id" => @thread}) == @thread
    assert Codex.native_session_id(session, %{"session_id" => "../etc"}) == nil
    assert Codex.native_session_id(session, %{}) == nil
  end

  describe "in_use/2" do
    test "reads the model and effort of the last turn", %{rollout: rollout, session: session} do
      write(rollout, turn(@turn, %{model: "gpt-5.6-luna", effort: "low"}))
      assert Codex.in_use(session, %{}) == %{model: "gpt-5.6-luna", effort: "low"}
    end

    test "takes the model's default effort from the catalogue when the turn names none",
         %{home: home, rollout: rollout, session: session} do
      write(rollout, turn(@turn, %{model: "gpt-5.6-luna"}))

      File.write!(
        Path.join(home, "models_cache.json"),
        Jason.encode!(%{
          models: [
            %{
              slug: "gpt-5.6-luna",
              visibility: "list",
              default_reasoning_level: "medium",
              supported_reasoning_levels: [%{effort: "low"}, %{effort: "medium"}]
            }
          ]
        })
      )

      assert Codex.in_use(session, %{}) == %{model: "gpt-5.6-luna", effort: "medium"}
    end

    test "falls back on the model a hook names", %{session: session} do
      assert Codex.in_use(session, %{"model" => "gpt-6-luna"}) == %{model: "gpt-6-luna"}
    end
  end

  describe "options/0" do
    test "are the models Codex lists for the account, and the levels they take",
         %{home: home} do
      File.write!(
        Path.join(home, "models_cache.json"),
        Jason.encode!(%{
          models: [
            %{
              slug: "gpt-hidden",
              visibility: "hide",
              supported_reasoning_levels: [%{effort: "ultra"}]
            },
            %{
              slug: "gpt-6-luna",
              visibility: "list",
              supported_reasoning_levels: [
                %{effort: "max"},
                %{effort: "low"},
                %{effort: "medium"}
              ]
            },
            %{
              slug: "gpt-5.6-luna",
              visibility: "list",
              supported_reasoning_levels: [%{effort: "high"}]
            }
          ]
        })
      )

      options = Codex.options()
      assert options.models == ~w(gpt-6-luna gpt-5.6-luna)
      assert options.efforts == ~w(low medium high max)
      assert Regex.match?(options.model_pattern, "gpt-7")
      refute Regex.match?(options.model_pattern, "opus")
    end

    test "configured models and efforts come first, and without a catalogue there are defaults" do
      assert Codex.options().models == []
      assert Codex.options().efforts == ~w(low medium high xhigh)

      Application.put_env(:joseph, Codex,
        home: Transcript.home(),
        models: ~w(gpt-a gpt-b),
        efforts: ~w(low high)
      )

      assert %{models: ~w(gpt-a gpt-b), efforts: ~w(low high)} = Codex.options()
    end
  end
end
