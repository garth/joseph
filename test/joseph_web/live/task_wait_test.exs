defmodule JosephWeb.TaskWaitTest do
  @moduledoc """
  A task that waits for something that is not a person says so on its card
  and on its page, and is not in the Needs you list.
  """

  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    Fake.observe()
    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Set up the backup", name: "backup"})
    %{coordinator: coordinator, task: task}
  end

  defp wait(task) do
    {:ok, %{until: until}} =
      task.id |> Sessions.get_session() |> Tasks.declare_wait("the first backup to finish", 60)

    :ok = Sessions.signal(task.id, "turn_ended", %{})
    DateTime.to_iso8601(until)
  end

  test "the card says what it waits for and until when, live, and nobody is asked anything",
       %{conn: conn, coordinator: coordinator, task: task} do
    {:ok, view, _html} = live(conn, ~p"/")
    card = "#task-#{task.id}"
    refute has_element?(view, "#{card}-wait")

    until = wait(task)

    assert has_element?(view, "#{card}-wait", "Waits for the first backup to finish")
    assert has_element?(view, "#{card}-wait time[phx-hook=LocalTime][datetime='#{until}']")
    assert has_element?(view, "#{card} [data-attention=waiting]", "waiting")
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")

    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "How far is it?")
    refute has_element?(view, "#{card}-wait")
    refute has_element?(view, "#{card} [data-attention]")
  end

  test "the task's page says so too, with no warning, until the time is up",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#task-wait")

    until = wait(task)

    assert has_element?(view, "#task-wait[role=status]", "Nothing is needed from you")
    assert has_element?(view, "#task-wait-line time[datetime='#{until}']")
    refute has_element?(view, "#attention")

    :ok = Tasks.check_waits(DateTime.add(DateTime.utc_now(), 61, :minute))
    assert_receive {:harness, :send, _, _}
    refute has_element?(view, "#task-wait")
  end
end
