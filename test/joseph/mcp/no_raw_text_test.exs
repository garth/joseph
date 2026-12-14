defmodule Joseph.MCP.NoRawTextTest do
  @moduledoc """
  Secrets put into a conversation with Joseph and into a task never come
  back out of any tool Joseph has, after a reset: what the user typed,
  what Joseph said, the brief, the task's name, its progress notes, its
  report, an artefact's summary, its log, its screen and a report of a
  prompt it waited at.
  """

  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.History.Masks
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Tasks

  @token "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"
  @password "hunter2-Xq9"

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

    # Joseph starts a task that holds them in its brief and its name.
    {:ok, task} =
      Tasks.start_task(joseph, %{
        brief: "Deploy with DB_PASSWORD=#{@password} and the token #{@token}.",
        name: "Deploy with #{@token}"
      })

    task = Sessions.get_session(task.id)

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

    {:ok, _} =
      Tasks.complete_task(Sessions.get_session(task.id), %{
        outcome: "Done. I used password: #{@password} and #{@token}.",
        changes: ["Set DB_PASSWORD=#{@password}"],
        artefacts: [%{path: "https://example.com/report", summary: "Report for #{@token}"}]
      })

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
      "list_tasks" => %{"include_archived" => true},
      "get_task" => %{"task_id" => task_id, "events" => 100},
      "read_task_log" => %{"task_id" => task_id},
      "send_to_task" => %{"task_id" => task_id, "body" => "Thanks"},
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
      "list_artefacts" => %{},
      "create_schedule" => %{"id" => "nothing"},
      "list_schedules" => %{},
      "pause_schedule" => %{"id" => "nothing", "paused" => true},
      "delete_schedule" => %{"id" => "nothing"},
      "list_conversations" => %{},
      "read_conversation" => %{"conversation" => 1, "reports" => true},
      "search_conversations" => %{"query" => "deploy"},
      "memory" => %{"command" => "view", "path" => "/memories"},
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
      "get_widget" => %{"id" => "nothing"},
      "apply_widget_request" => %{"request" => "nothing", "decision" => "reject"}
    }
  end
end
