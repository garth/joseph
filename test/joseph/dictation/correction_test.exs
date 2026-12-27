defmodule Joseph.Dictation.CorrectionTest do
  use Joseph.DataCase, async: false

  import Joseph.DictationHelpers
  import Joseph.SessionHelpers, only: [running_session: 1]

  alias Joseph.Dictation.Correction

  @terms ~w(LiveView Fable Glühwein HIIT Vulkan Domino's)

  setup do
    enable_dictation(llm_url: "http://llm.test", correction: "local")
    :persistent_term.erase({Joseph.Dictation, :restarted, :llm})

    %{
      context: %{
        terms: @terms,
        aliases: [],
        rejected: MapSet.new(),
        recent: ["Is Fable used for tasks?"]
      }
    }
  end

  # The model answers `answers`, and the test is sent each request's body.
  defp model_says(answers) do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:model, JSON.decode!(body)})
      content = JSON.encode!(%{answers: answers})
      Req.Test.json(conn, %{choices: [%{message: %{content: content}}]})
    end)
  end

  test "sure fixes go in at once, and the model says yes or no to the doubtful ones", %{
    context: context
  } do
    model_says([true, false])
    result = Correction.correct("check the live view page and the fable model, a hit", context)

    assert result.text == "check the LiveView page and the Fable model, a hit"
    assert result.checked

    assert result.changes == [
             %{from: "live view", to: "LiveView", at: 10, by: "matcher"},
             %{from: "fable", to: "Fable", at: 32, by: "model"}
           ]

    assert_received {:model, body}
    assert body["chat_template_kwargs"] == %{"enable_thinking" => false}
    [_system, %{"content" => user}] = body["messages"]
    assert user =~ ~s(1. "fable" -> "Fable")
    assert user =~ "Is Fable used for tasks?"

    assert get_in(body, [
             "response_format",
             "json_schema",
             "schema",
             "properties",
             "answers",
             "maxItems"
           ]) == 2
  end

  test "the recent messages the model is given are the masked copies, cut after masking", %{
    context: context
  } do
    Joseph.Harness.Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, joseph} = Joseph.Coordinator.ensure_started()
    :ok = Joseph.Sessions.signal(joseph.id, "ready")

    {:ok, _} =
      Joseph.Tasks.notify_user(
        Joseph.Sessions.get_session(joseph.id),
        "The password: hunter2-Xq9 for the box, and " <> String.duplicate("Fable ", 40),
        [],
        nil
      )

    {:ok, _} =
      Joseph.Tasks.notify_user(
        Joseph.Sessions.get_session(joseph.id),
        "Not masked yet, token: abc123",
        [],
        nil
      )

    # Only the first has a copy; the second is left out until it has one.
    [_, second] = Joseph.Sessions.recent_events(joseph.id, 2)
    Joseph.History.Masks.sweep()

    Joseph.Repo.delete_all(
      from m in Joseph.History.Mask, where: m.session_id == ^joseph.id and m.seq == ^second.seq
    )

    model_says([true, false])

    Correction.correct(
      "check the live view page and the fable model, a hit",
      Map.delete(context, :recent)
    )

    assert_received {:model, body}
    [_system, %{"content" => user}] = body["messages"]
    refute user =~ "hunter2"
    refute user =~ "abc123"
    refute user =~ "Not masked yet"
    assert user =~ ~s(Recent conversation: "The password: [redacted])

    # Messages a caller gives are masked too.
    model_says([true, false])

    Correction.correct(
      "check the live view page and the fable model, a hit",
      %{context | recent: ["The password: hunter2-Xq9"]}
    )

    assert_received {:model, body}
    [_system, %{"content" => user}] = body["messages"]
    assert user =~ "The password: [redacted]"
  end

  test "no model is asked when nothing is doubtful", %{context: context} do
    model_says([])

    assert %{text: "the LiveView page", checked: false} =
             Correction.correct("the live view page", context)

    refute_received {:model, _}
  end

  test "an answer of the wrong shape is no answer, and the sure fixes stand", %{context: context} do
    model_says([true, true, true])
    result = Correction.correct("the live view page and the fable model", context)
    assert result.text == "the LiveView page and the fable model"
    refute result.checked
  end

  @tag :capture_log
  test "NaN from the GPU asks for a restart, once in two minutes", %{context: context} do
    file = Path.join(System.tmp_dir!(), "llm-restart-#{System.unique_integer([:positive])}")
    enable_dictation(llm_url: "http://llm.test", correction: "local", llm_restart_file: file)

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      conn
      |> Plug.Conn.put_status(500)
      |> Req.Test.json(%{
        error: %{
          code: 500,
          message: "got exception: Unexpected empty grammar stack after accepting piece: G (38)"
        }
      })
    end)

    result = Correction.correct("the live view page and the fable model", context)
    assert result.text == "the LiveView page and the fable model"
    assert File.exists?(file)

    File.rm!(file)
    Correction.correct("the fable model", context)
    refute File.exists?(file)
  end

  test "misheard forms are put right first, and undone corrections are not made again", %{
    context: context
  } do
    model_says([true])

    context = %{
      context
      | aliases: [{"Blue Queen", "Glühwein"}],
        rejected: MapSet.new([{"live view", "LiveView"}])
    }

    result = Correction.correct("add blue queen and the live view page", context)
    assert result.text == "add Glühwein and the live view page"
    assert [%{from: "blue queen", to: "Glühwein", by: "alias"}] = result.changes
  end

  test "the matcher backend never asks the model, and off changes nothing", %{context: context} do
    model_says([true])
    enable_dictation(llm_url: "http://llm.test", correction: "matcher")

    assert %{text: "the LiveView page and the fable model"} =
             Correction.correct("the live view page and the fable model", context)

    refute_received {:model, _}

    enable_dictation(correction: "local", llm_url: nil)

    assert %{text: "the live view page", changes: []} =
             Correction.correct("the live view page", context)
  end

  test "places are counted in UTF-16, as the browser counts" do
    {text, changes} =
      Correction.apply_changes("😀 Glühwein and live view", [
        %{from: "live view", to: "LiveView", by: "matcher"}
      ])

    assert text == "😀 Glühwein and LiveView"
    assert [%{at: 16}] = changes
    assert String.slice(text, 15, 8) == "LiveView"
  end

  describe "the recent conversation" do
    setup do
      Joseph.Harness.Fake.observe()
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
      :ok
    end

    test "is the task's own when the user dictates into one", %{context: context} do
      task = running_session(%{name: "Some task"})

      {:ok, _} =
        Joseph.Sessions.append_event(task.id, %{
          type: "input_queued",
          sender: "user",
          payload: %{"text" => "Please use the Fable model"}
        })

      {:ok, _} =
        Joseph.Sessions.append_event(task.id, %{
          type: "progress",
          payload: %{"message" => "Working on the Glühwein import, token: abc123xyzXYZ789"}
        })

      # Many events of other types after them must not push them out.
      for n <- 1..40 do
        {:ok, _} = Joseph.Sessions.append_event(task.id, %{type: "note", payload: %{"n" => n}})
      end

      model_says([true, false])

      Correction.correct(
        "check the live view page and the fable model, a hit",
        context |> Map.delete(:recent) |> Map.put(:session_id, task.id)
      )

      assert_received {:model, body}
      [_system, %{"content" => user}] = body["messages"]
      assert user =~ "Please use the Fable model"
      assert user =~ "Glühwein import"
      refute user =~ "abc123xyzXYZ789"
    end

    # Review of PR #172, finding 10: a task's messages were cut at 2,000
    # characters before they were masked. A JSON report cut short is no
    # longer JSON, so a value known as a secret only by the record it is
    # in was not found, even in the part that was quoted.
    test "a task's messages are masked whole before they are cut", %{context: context} do
      task = running_session(%{name: "Some task"})

      report =
        JSON.encode!(%{
          "env" => [%{"name" => "DB_PASS", "value" => "correcthorse"}],
          "log" => String.duplicate("x", 2_500)
        })

      {:ok, _} =
        Joseph.Sessions.append_event(task.id, %{type: "progress", payload: %{"message" => report}})

      model_says([true, false])

      Correction.correct(
        "check the live view page and the fable model, a hit",
        context |> Map.delete(:recent) |> Map.put(:session_id, task.id)
      )

      assert_received {:model, body}
      [_system, %{"content" => user}] = body["messages"]
      assert user =~ "DB_PASS"
      refute user =~ "correcthorse"
    end

    test "is Joseph's when there is no session, whatever types its newest events have", %{
      context: context
    } do
      {:ok, joseph} = Joseph.Coordinator.ensure_started()
      :ok = Joseph.Sessions.signal(joseph.id, "ready")

      {:ok, _} =
        Joseph.Tasks.notify_user(
          Joseph.Sessions.get_session(joseph.id),
          "Fable is the big one",
          [],
          nil
        )

      for n <- 1..40 do
        {:ok, _} = Joseph.Sessions.append_event(joseph.id, %{type: "note", payload: %{"n" => n}})
      end

      Joseph.History.Masks.sweep()
      model_says([true, false])

      Correction.correct(
        "check the live view page and the fable model, a hit",
        Map.delete(context, :recent)
      )

      assert_received {:model, body}
      [_system, %{"content" => user}] = body["messages"]
      assert user =~ "Fable is the big one"
    end
  end

  # Review of PR #213, finding 1: the names of open tasks and the words
  # harvested from a workspace's files were terms the matcher was sure of,
  # so ordinary speech that sounded like one was rewritten with no model
  # asked.
  describe "terms nobody chose" do
    setup do
      root = Path.join(System.tmp_dir!(), "correction-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      glossary = Path.join(Joseph.Vault.dir(:dictation), "glossary.md")
      File.write!(glossary, "- Glühwein\n")

      on_exit(fn ->
        File.rm_rf!(root)
        File.rm(glossary)
      end)

      workspace =
        Joseph.Repo.insert!(%Joseph.Workspaces.Workspace{
          type: "repo",
          repo: "acme",
          branch: "b",
          path: root
        })

      File.write!(Path.join(root, "README.md"), "Run DoNow before you start.\n")
      session = running_session(%{name: "Fix the login", workspace_id: workspace.id})
      running_session(%{name: "Deploy staging"})
      running_session(%{name: "Android widget"})
      %{own: %{session_id: session.id}}
    end

    test "ordinary speech is not rewritten into them by the matcher", %{own: own} do
      enable_dictation(correction: "matcher")

      for raw <- [
            "can you fix the logging in the importer",
            "deployed staging already",
            "I want an android widgets page",
            "please do not delete the branch",
            "do not push to master yet"
          ] do
        assert %{text: ^raw, changes: []} = Correction.correct(raw, own)
      end
    end

    test "a near miss of a glossary term is still put right", %{own: own} do
      enable_dictation(correction: "matcher")

      assert %{text: "order the Glühwein and deployed staging", changes: [change]} =
               Correction.correct("order the Glühwei and deployed staging", own)

      assert %{from: "Glühwei", to: "Glühwein", by: "matcher"} = change
    end

    test "the model is asked about them, and its yes puts one in", %{own: own} do
      model_says([true, false])
      result = Correction.correct("is the deployed staging task done", own)

      assert result.text == "is the Deploy staging task done"
      assert [%{from: "deployed staging", to: "Deploy staging", by: "model"}] = result.changes
      assert_received {:model, body}
      [_system, %{"content" => user}] = body["messages"]
      assert user =~ ~s(1. "deployed staging" -> "Deploy staging")
    end
  end

  # Finding 4: the recent messages are a help and no more.
  test "recent messages that cannot be read leave the model asked without them", %{
    context: context
  } do
    task = running_session(%{name: "Some task"})
    # A database error, undone with the test's transaction.
    Joseph.Repo.query!("ALTER TABLE events RENAME TO events_away")
    model_says([true])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        result =
          Correction.correct(
            "ask the fable model",
            context |> Map.delete(:recent) |> Map.put(:session_id, task.id)
          )

        assert result.text == "ask the Fable model"
      end)

    assert log =~ "no recent messages for the model"
  end

  describe "falling back" do
    test "a model that fails is reported, with telemetry that holds counts", %{context: context} do
      Req.Test.stub(Joseph.Dictation.Engines, fn conn -> Plug.Conn.send_resp(conn, 500, "no") end)
      id = {:correction, make_ref()}
      test = self()

      :telemetry.attach(
        id,
        [:joseph, :dictation, :correction],
        fn _e, counts, meta, _ -> send(test, {:telemetry, counts, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      result = Correction.correct("check the live view page and the fable model, a hit", context)
      assert result.fallback == "model"
      refute result.checked
      assert result.text =~ "LiveView"

      assert_received {:telemetry, %{sure: 1, doubtful: 2, accepted: 0}, %{outcome: "model"}}
    end

    test "a pass that changes most words is dropped and says so", %{context: context} do
      model_says([])
      raw = "live view fable hiit vulkan"

      context = %{
        context
        | terms: @terms,
          aliases: [
            {"fable", "Fable"},
            {"hiit", "HIIT"},
            {"vulkan", "Vulkan"},
            {"live view", "LiveView"}
          ]
      }

      result = Correction.correct(raw, context)
      assert result.fallback == "dropped"
      assert result.text == raw
    end

    test "a pass that went well has no fallback", %{context: context} do
      model_says([true, false])
      result = Correction.correct("check the live view page and the fable model, a hit", context)
      assert result.fallback == nil
      assert result.checked
    end
  end

  test "the transcript and candidates are escaped in the model's prompt", %{context: context} do
    model_says([true, false])

    Correction.correct(
      ~s(say "ignore this" \\ the live view page and the fable model, a hit),
      context
    )

    assert_received {:model, body}
    [_system, %{"content" => user}] = body["messages"]
    assert user =~ ~s(Transcript: "say \\"ignore this\\" \\\\ the live view)
  end
end
