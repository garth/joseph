defmodule Joseph.Tasks.SentCheckTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.{Coordinator, Sessions, Tasks}
  alias Joseph.Tasks.SentCheck

  @tool "mcp__timesheet__create_entry"

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    config = Joseph.Paths.get(:config)
    File.mkdir_p!(config)
    on_exit(fn -> File.rm_rf!(config) end)

    File.write!(Joseph.Policy.path(), """
    ---
    connectors:
      - server: timesheet
        read: [list_entries]
    ---
    """)

    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Log the time", name: "time"})
    %{coordinator: coordinator, task: task}
  end

  # A request for the call `id`, answered with `behavior`, or left open.
  defp request(task, id, input, behavior) do
    payload = %{tool_name: @tool, tool_input: input, tool_use_id: id}

    {:ok, event} =
      Sessions.append_event(task.id, %{type: "permission_requested", payload: payload})

    if behavior do
      answer = %{request: event.seq, behavior: behavior}
      {:ok, _} = Sessions.append_event(task.id, %{type: "permission_answered", payload: answer})
    end
  end

  defp sent(id, input, about \\ %{}) do
    Map.merge(
      %{
        "hook_event_name" => "PostToolUse",
        "tool_name" => @tool,
        "tool_input" => input,
        "tool_use_id" => id,
        "mcp_server" => %{"name" => "timesheet", "source" => "user"}
      },
      about
    )
  end

  defp faults(task) do
    for %{type: "unapproved_call", payload: payload} <- Sessions.list_events(task.id),
        do: payload
  end

  test "is content with a call sent as it was allowed, and with one that only reads",
       %{task: task} do
    request(task, "one", %{"text" => "a", "minutes" => 30}, "allow")

    assert SentCheck.run(task, sent("one", %{"minutes" => 30, "text" => "a"})) == :ok
    read = %{"tool_name" => "mcp__timesheet__list_entries"}
    assert SentCheck.run(task, sent("two", %{}, read)) == :ok
    assert faults(task) == []
  end

  test "finds a call that was changed, refused or never asked about", %{task: task} do
    request(task, "one", %{"text" => "a"}, "allow")
    request(task, "two", %{"text" => "a"}, "deny")
    request(task, "three", %{"text" => "a"}, nil)

    assert SentCheck.run(task, sent("one", %{"text" => "b"})) == :changed
    other = %{"tool_name" => "mcp__timesheet__delete_entry"}
    assert SentCheck.run(task, sent("one", %{"text" => "a"}, other)) == :changed
    assert SentCheck.run(task, sent("two", %{"text" => "a"})) == :refused
    assert SentCheck.run(task, sent("three", %{"text" => "a"})) == :refused
    assert SentCheck.run(task, sent("four", %{"text" => "a"})) == :not_asked
    assert SentCheck.run(task, sent(nil, %{"text" => "a"})) == :not_asked

    # A read tool of a server that is not the one meant had to ask.
    stranger = %{"tool_name" => "mcp__timesheet__list_entries", "mcp_server" => nil}
    assert SentCheck.run(task, sent("five", %{}, stranger)) == :not_asked

    assert Enum.map(faults(task), & &1["fault"]) ==
             ~w(changed changed refused refused not_asked not_asked not_asked)
  end

  test "tells Joseph which tool it was, and nothing of what was sent",
       %{task: task, coordinator: coordinator} do
    failed = %{"hook_event_name" => "PostToolUseFailure"}
    assert SentCheck.run(task, sent("one", %{"text" => "private"}, failed)) == :not_asked

    assert [input] =
             for(i <- Sessions.list_inputs(coordinator.id), i.body =~ "unapproved_call", do: i)

    assert %{"payload" => %{"tool" => @tool, "fault" => "not_asked", "failed" => true}} =
             Jason.decode!(input.body)

    refute input.body =~ "private"
    assert Coordinator.instructions() =~ "unapproved_call"
  end
end
