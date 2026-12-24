defmodule Joseph.MCP.NoRawTextTest do
  @moduledoc """
  Secrets put into a conversation with Joseph and into a task never come
  back out of any tool Joseph has, after a reset: what the user typed,
  what Joseph said, the brief, the task's name, its progress notes, its
  report, an artefact's summary, its log, its screen, a report of a
  prompt it waited at, a message sent to it and a schedule's prompt. The
  memory and the widgets refuse a secret when it is written, and are read
  back too.
  """

  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.History.Masks
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Tasks

  import Joseph.SessionHelpers
  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  @token "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"
  @password "hunter2-Xq9"

  @widget %{
    "title" => "Deploys",
    "icon" => "hero-check-circle",
    "data" => %{"values" => %{"state" => "string"}},
    "body" => %{"type" => "status", "label" => "Last deploy", "value" => %{"$value" => "state"}}
  }

  @memory """
  ---
  name: deploys
  description: How deploys are run
  type: project
  source: user
  ---

  Deploys run from the CI.
  """

  # What may not appear anywhere: the secrets, and a piece of each.
  @pieces [@token, "R7xK2mQ9vL4pZ8wN3", "jH6tY1cF5bD0sA2gE7u", @password, "hunter2"]

  setup do
    Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  test "no tool of Joseph's gives back a secret from an earlier conversation or a task",
       %{session: first} do
    # Conversation 1: the user and Joseph both write the secrets.
    {:ok, _input} =
      Coordinator.send_message("Deploy with GH_TOKEN=#{@token} and password: #{@password}")

    :ok = Sessions.signal(first.id, "turn_ended")
    joseph = Sessions.get_session(first.id)

    {:ok, _} =
      Tasks.notify_user(joseph, "Noted, password: #{@password} and #{@token}.", [], nil)

    # Joseph starts a task that holds them in its brief and its name, and
    # sends it a message that holds them.
    {:ok, task} =
      Tasks.start_task(joseph, %{
        brief: "Deploy with DB_PASSWORD=#{@password} and the token #{@token}.",
        name: "Deploy with #{@token}"
      })

    task = Sessions.get_session(task.id)

    {:ok, _} =
      Tasks.send_to_task(joseph, task.id, "Use password: #{@password} and #{@token}", %{
        idempotency_key: "deploy-secret"
      })

    # A schedule holds them in its prompt: nothing refuses them there.
    assert {:ok, _} =
             Tools.call(joseph, "create_schedule", %{
               "id" => "deploy",
               "when" => "0 9 * * *",
               "time_zone" => "Europe/London",
               "prompt" => "Deploy with GH_TOKEN=#{@token} and password: #{@password}"
             })

    # The memory and the widgets refuse them, and keep what holds none.
    secret_memory = String.replace(@memory, "from the CI.", "with GH_TOKEN=#{@token}.")

    assert {:error, _} =
             Tools.call(joseph, "memory", %{
               "command" => "create",
               "path" => "/memories/deploys.md",
               "file_text" => secret_memory
             })

    assert {:ok, _} =
             Tools.call(joseph, "memory", %{
               "command" => "create",
               "path" => "/memories/deploys.md",
               "file_text" => @memory
             })

    assert {:error, _} =
             Tools.call(joseph, "create_widget", %{
               "id" => "deploys",
               "spec" => Map.put(@widget, "title", "Deploys with #{@token}")
             })

    assert {:ok, _} = Tools.call(joseph, "create_widget", %{"id" => "deploys", "spec" => @widget})

    assert {:error, _} =
             Tools.call(joseph, "set_widget_data", %{
               "id" => "deploys",
               "values" => %{"state" => "password: #{@password}"}
             })

    assert {:ok, _} =
             Tools.call(joseph, "set_widget_data", %{
               "id" => "deploys",
               "values" => %{"state" => "passing"}
             })

    # The task writes them in a progress note, its log and its terminal,
    # waits at a prompt with them on its screen, and reports them.
    {:ok, _} =
      Tasks.report_progress(task, "Using password: #{@password}", %{"token" => @token})

    Fake.log([
      %{kind: "said", at: "2026-12-13T09:00:00.000Z", text: "I exported GH_TOKEN=#{@token}"},
      %{kind: "tool_result", at: "2026-12-13T09:00:01.000Z", tool: "Bash", text: @token}
    ])

    Fake.shows("$ echo $GH_TOKEN\n#{@token}\n$ ")
    Fake.tail("$ cat .env\nGH_TOKEN=#{@token}\npassword: #{@password}")

    :ok =
      Sessions.signal(task.id, "notification", %{
        "waiting" => "permission_prompt",
        "message" => "Allow curl -H 'Authorization: Bearer #{@token}'?"
      })

    report = %{
      outcome: "Done. I used password: #{@password} and #{@token}.",
      changes: ["Set DB_PASSWORD=#{@password}"],
      artefacts: [%{path: "https://example.com/report", summary: "Report for #{@token}"}]
    }

    # The first call hands over the message it may not have read.
    {:error, {:unread_input, _}} =
      task.id |> Sessions.get_session() |> Tasks.complete_task(report) |> shown(task)

    {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), report)

    # The user resets. Conversation 2 has none of this in its context.
    {:ok, second} = Coordinator.restart()
    :ok = Sessions.signal(second.id, "ready")
    Masks.sweep()

    arguments = arguments(task.id)
    listed = second |> Tools.list() |> Enum.map(& &1.name)

    # A tool added later needs arguments here, so that it is checked too.
    assert listed -- Map.keys(arguments) == []

    for name <- listed do
      result = Tools.call(second, name, arguments[name])
      text = inspect(result, limit: :infinity, printable_limit: :infinity)

      for piece <- @pieces do
        refute text =~ piece, "#{name} gave back #{inspect(piece)}: #{text}"
      end
    end

    # And the tools did read what holds the secrets, masked.
    assert {:ok, read} =
             Tools.call(second, "read_conversation", %{"conversation" => 1, "reports" => true})

    assert inspect(read) =~ "[redacted]"

    assert {:ok, %{events: events}} =
             Tools.call(second, "get_task", %{"task_id" => task.id, "events" => 1_000})

    assert length(events) > 3
    assert Enum.any?(events, &(&1.type == "task_completed"))
    assert inspect(events) =~ "[redacted]"

    assert {:ok, %{entries: [_, _]}} =
             Tools.call(second, "read_task_log", %{"task_id" => task.id})

    # The schedule, the widget and the memory were read, not refused.
    assert {:ok, %{schedules: [schedule]}} = Tools.call(second, "list_schedules", %{})
    assert schedule.id == "deploy"
    assert schedule.prompt_preview =~ "[redacted]"

    assert {:ok, %{schedule: whole}} = Tools.call(second, "get_schedule", %{"id" => "deploy"})
    assert whole.prompt =~ "[redacted]"

    assert {:ok, %{id: "deploys", values: %{"state" => "passing"}}} =
             Tools.call(second, "get_widget", %{"id" => "deploys"})

    assert {:ok, %{result: text}} =
             Tools.call(second, "memory", %{"command" => "view", "path" => "/memories/deploys.md"})

    assert text =~ "Deploys run from the CI."

    # A key belongs to its sender, so a message sent with the key of one
    # from the conversation before is a new message, not that one given
    # back: the task has completed and takes it no more.
    assert {:error, refusal} =
             Tools.call(second, "send_to_task", %{
               "task_id" => task.id,
               "body" => "Thanks",
               "idempotency_key" => "deploy-secret"
             })

    refute refusal =~ @password
    refute refusal =~ @token
  end

  test "react_to_user gives back the quote of the user's message masked", %{session: session} do
    {:ok, _} = Coordinator.send_message("Deploy with password: #{@password}")

    assert {:ok, %{event: event}} = Tools.call(session, "react_to_user", %{"emoji" => "👍"})
    refute inspect(event) =~ "hunter2"
    assert inspect(event) =~ "[redacted]"
  end

  test "get_task withholds an event JSON cannot encode, and still answers", %{session: session} do
    {:ok, task} = Tasks.start_task(Sessions.get_session(session.id), %{brief: "Count"})
    {:ok, _} = Tasks.report_progress(Sessions.get_session(task.id), "first note")

    # A sender with a byte that is not UTF-8, which the column takes.
    Joseph.Repo.query!(
      "UPDATE events SET sender = ? WHERE session_id = ? AND type = 'progress'",
      [<<"session/", 255>>, task.id]
    )

    assert {:ok, %{events: events}} =
             Tools.call(session, "get_task", %{"task_id" => task.id, "events" => 100})

    assert %{payload: %{"withheld" => _}} = Enum.find(events, &(&1.type == "progress"))
  end

  test "get_task gives at most 100 events", %{session: session} do
    {:ok, task} = Tasks.start_task(Sessions.get_session(session.id), %{brief: "Count"})

    for n <- 1..110 do
      {:ok, _} = Tasks.report_progress(Sessions.get_session(task.id), "note #{n}")
    end

    assert {:ok, %{events: events}} =
             Tools.call(session, "get_task", %{"task_id" => task.id, "events" => 1_000})

    assert length(events) == 100
    assert List.last(events).payload["message"] == "note 110"
  end

  # Arguments for every tool Joseph has: real ones for those that read,
  # and harmless ones for those that change something.
  defp arguments(task_id) do
    missing = Ecto.UUID.generate()

    %{
      "start_task" => %{"brief" => "Check the weather", "name" => "weather"},
      "list_tasks" => %{"include_archived" => true, "full" => true},
      "get_task" => %{"task_id" => task_id, "events" => 100},
      "read_task_log" => %{"task_id" => task_id},
      "send_to_task" => %{
        "task_id" => task_id,
        "body" => "Thanks",
        "idempotency_key" => "deploy-secret"
      },
      "resolve_message" => %{"task_id" => missing, "hold" => 1, "action" => "drop"},
      "cancel_task" => %{"task_id" => missing},
      "archive_task" => %{"task_id" => missing},
      "notify_user" => %{"message" => "Hello again"},
      "react_to_user" => %{"emoji" => "👍"},
      "list_topics" => %{},
      "rename_topic" => %{"from" => "Nothing", "to" => "Something"},
      "move_messages" => %{"messages" => [], "to" => "General"},
      "tag_messages" => %{"messages" => []},
      "promote_workspace" => %{"task_id" => missing, "name" => "notes"},
      "list_repos" => %{},
      "get_usage" => %{},
      "get_phone_location" => %{},
      "list_artefacts" => %{},
      "create_schedule" => %{"id" => "nothing"},
      "list_schedules" => %{},
      "get_schedule" => %{"id" => "deploy"},
      "pause_schedule" => %{"id" => "deploy", "paused" => true},
      "delete_schedule" => %{"id" => "nothing"},
      "list_conversations" => %{},
      "read_conversation" => %{"conversation" => 1, "reports" => true},
      "search_conversations" => %{"query" => "deploy"},
      "memory" => %{"command" => "view", "path" => "/memories/deploys.md"},
      "widget_schema" => %{},
      "create_widget" => %{"id" => "nothing"},
      "update_widget" => %{"id" => "nothing"},
      "delete_widget" => %{"id" => "nothing"},
      "restore_widget" => %{"id" => "nothing"},
      "set_widget_data" => %{"id" => "nothing"},
      "append_widget_data" => %{"id" => "nothing"},
      "remove_widget_data" => %{"id" => "nothing"},
      "arrange_widgets" => %{},
      "list_widgets" => %{},
      "get_widget" => %{"id" => "deploys"},
      "apply_widget_request" => %{"request" => "nothing", "decision" => "reject"},
      "set_workspace_icon" => %{"workspace" => "no-such-project", "detect" => true},
      "clear_workspace_icon" => %{"workspace" => "no-such-project"},
      "link_tasks" => %{"a" => task_id, "b" => missing, "purpose" => "review"},
      "unlink_tasks" => %{"a" => task_id, "b" => missing},
      "resume_chain" => %{"chain" => "c_999"},
      "end_chain" => %{"chain" => "c_999", "reason" => "done"}
    }
  end
end
