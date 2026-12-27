defmodule JosephWeb.ResetWaitTest do
  @moduledoc """
  A task that waits for its harness's usage limit to reset says so on its
  card and on its page, with the time for the browser to put in its zone.
  """

  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Tasks.Resets

  @limit %{"error" => "usage_limit_exceeded", "last_assistant_message" => "Usage limit."}
  @until ~U[2026-12-13 21:18:00.000000Z]

  setup do
    Fake.observe()
    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the login", name: "fix-login"})
    %{task: task}
  end

  defp wait(task) do
    :ok = Sessions.signal(task.id, "turn_failed", @limit)
    {:ok, _} = Sessions.limit_wait(task.id, {:until, @until, "usage"})
  end

  test "the card says the task waits and until when, and that it needs nobody",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/")
    card = "#task-#{task.id}"
    refute has_element?(view, "#{card}-reset-wait")

    :ok = Sessions.signal(task.id, "turn_failed", @limit)
    assert has_element?(view, "#{card}-reset-wait", "Carries on once the usage limit")
    refute has_element?(view, "#{card}-reset-wait time")
    assert has_element?(view, "#{card} [data-reset-wait='claude-code']", "waiting for a reset")
    refute has_element?(view, "#{card} [data-attention]")

    {:ok, _} = Sessions.limit_wait(task.id, {:until, @until, "usage"})

    assert has_element?(
             view,
             "#{card}-reset-wait time[phx-hook=LocalTime][datetime='2026-12-13T21:18:00.000000Z']"
           )

    # Once it has been told to carry on, the line goes.
    Resets.run(DateTime.add(@until, 1))
    assert_receive {:harness, :send, _, _}
    refute has_element?(view, "#{card}-reset-wait")
    refute has_element?(view, "#{card} [data-reset-wait]")
  end

  test "a task that waits is not in the Needs you list, and one left stopped is, live",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/")

    wait(task)
    assert has_element?(view, "#task-#{task.id}-reset-wait")
    assert Joseph.Needs.list() == []
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")

    {:ok, _} = Sessions.limit_wait(task.id, {:cancel, %{sender: "user"}})
    assert has_element?(view, "#needs-heading #needs-count", "1")
    assert has_element?(view, "#tasks-attention", "1")
  end

  test "the task's page says so too, and its button leaves the task stopped",
       %{conn: conn, task: task} do
    wait(task)
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "#reset-wait-line time[datetime='2026-12-13T21:18:00.000000Z']")
    assert has_element?(view, "#cancel-reset-wait", "Leave it stopped")
    refute has_element?(view, "#attention")
    # The log is plain text, so it gives the time in UTC and says so.
    assert has_element?(view, "#events", "until 21:18 UTC on 13 December 2026")

    view |> element("#cancel-reset-wait") |> render_click()

    refute has_element?(view, "#reset-wait")
    assert has_element?(view, "#attention")
    assert Sessions.get_session(task.id).wait_for == nil

    Resets.run(DateTime.add(@until, 1))
    refute_receive {:harness, :send, _, _}, 50
  end
end
