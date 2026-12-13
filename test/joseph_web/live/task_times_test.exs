defmodule JosephWeb.TaskTimesTest do
  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest
  import JosephWeb.JosephComponents, only: [duration_label: 1]

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the login", name: "fix-login"})
    %{coordinator: coordinator, task: task}
  end

  # Moves a task's times, as if it had been there for a while.
  defp set_times(task, times) do
    Repo.update_all(from(s in Session, where: s.id == ^task.id), set: times)
    Sessions.get_session(task.id)
  end

  defp attribute(view, selector, name) do
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute(name)
  end

  defp iso(at), do: DateTime.to_iso8601(at)

  describe "duration_label/1" do
    test "gives seconds in the first minute, then minutes, hours and days" do
      assert duration_label(0) == "0 s"
      assert duration_label(59) == "59 s"
      assert duration_label(60) == "1 min"
      assert duration_label(12 * 60 + 40) == "12 min"
      assert duration_label(3600) == "1 h 00 min"
      assert duration_label(3600 + 5 * 60 + 59) == "1 h 05 min"
      assert duration_label(23 * 3600 + 59 * 60) == "23 h 59 min"
      assert duration_label(86_400) == "1 d 0 h"
      assert duration_label(2 * 86_400 + 3 * 3600 + 1800) == "2 d 3 h"
    end
  end

  describe "a task's card" do
    test "a running task gives the hook its start and no end", %{conn: conn, task: task} do
      task = set_times(task, started_at: DateTime.add(DateTime.utc_now(), -125))
      {:ok, view, _html} = live(conn, ~p"/")

      elapsed = "#task-#{task.id}-elapsed"
      assert has_element?(view, elapsed <> "[phx-hook=Elapsed]", "2 min")
      assert attribute(view, elapsed, "data-from") == [iso(task.started_at)]
      assert attribute(view, elapsed, "data-to") == []
      # The time beside it is the start, for the browser to put in its zone.
      assert attribute(view, "#task-#{task.id}-at", "datetime") == [iso(task.started_at)]
      assert has_element?(view, "#task-#{task.id}-times .sr-only", "Running for")
    end

    test "a task that has ended gives its end too, and keeps it when archived",
         %{conn: conn, coordinator: coordinator, task: task} do
      {:ok, view, _html} = live(conn, ~p"/")
      elapsed = "#task-#{task.id}-elapsed"
      assert attribute(view, elapsed, "data-to") == []

      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      started = ~U[2026-12-01 10:00:00.000000Z]
      ended = ~U[2026-12-01 11:05:30.000000Z]
      task = set_times(task, started_at: started, ended_at: ended)

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, elapsed, "1 h 05 min")
      assert attribute(view, elapsed, "data-from") == [iso(started)]
      assert attribute(view, elapsed, "data-to") == [iso(ended)]
      assert attribute(view, elapsed, "datetime") == ["PT3930S"]
      assert has_element?(view, "#task-#{task.id}-times .sr-only", "Took")

      {:ok, _} = Tasks.archive_task(coordinator, task.id)
      {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
      assert has_element?(view, elapsed, "1 h 05 min")
      assert attribute(view, elapsed, "data-to") == [iso(ended)]
    end

    test "the card takes its end when the task completes while the page is open",
         %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/")
      {:ok, done} = Tasks.complete_task(task, %{outcome: "done"})

      assert attribute(view, "#task-#{task.id}-elapsed", "data-to") == [iso(done.ended_at)]
    end

    test "a task still in the queue says it waits and shows when it was created",
         %{conn: conn, task: task} do
      task = set_times(task, status: "queued", started_at: nil)
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#task-#{task.id}-waiting", "waiting to start")
      refute has_element?(view, "#task-#{task.id}-elapsed")
      assert attribute(view, "#task-#{task.id}-at", "datetime") == [iso(task.created_at)]
    end

    test "a task that ended before it started shows no duration", %{conn: conn, task: task} do
      task = set_times(task, status: "cancelled", started_at: nil, ended_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#task-#{task.id}-elapsed")
      refute has_element?(view, "#task-#{task.id}-waiting")
      assert attribute(view, "#task-#{task.id}-at", "datetime") == [iso(task.created_at)]
    end
  end

  describe "a session's page" do
    test "a running task shows its start in full and counts on", %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

      assert has_element?(view, "#session-times", "Started")
      assert has_element?(view, "#session-times", "Running for")
      assert has_element?(view, "#session-started-at[phx-hook=LocalTime][data-full]")
      assert attribute(view, "#session-started-at", "datetime") == [iso(task.started_at)]
      assert attribute(view, "#session-elapsed", "data-from") == [iso(task.started_at)]
      assert attribute(view, "#session-elapsed", "data-to") == []
      refute has_element?(view, "#session-ended-at")
      # It started at once, so the queue is not mentioned.
      refute has_element?(view, "#session-queued-for")
    end

    test "a task that has ended shows its end and its total", %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      {:ok, done} = Tasks.complete_task(task, %{outcome: "done"})

      assert has_element?(view, "#session-times", "Took")
      assert attribute(view, "#session-ended-at", "datetime") == [iso(done.ended_at)]
      assert attribute(view, "#session-elapsed", "data-to") == [iso(done.ended_at)]
    end

    test "a task that waited in the queue says for how long", %{conn: conn, task: task} do
      set_times(task, started_at: DateTime.add(task.created_at, 245))
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

      assert has_element?(view, "#session-queued-for", "queued for 4 min")
    end

    test "a queued task waits to start, and one cancelled there never started",
         %{conn: conn, task: task} do
      task = set_times(task, status: "queued", started_at: nil)
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

      assert has_element?(view, "#session-waiting")
      assert attribute(view, "#session-created-at", "datetime") == [iso(task.created_at)]
      refute has_element?(view, "#session-elapsed")

      set_times(task, status: "cancelled", ended_at: DateTime.utc_now())
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

      assert has_element?(view, "#session-never-started")
      assert has_element?(view, "#session-ended-at")
      refute has_element?(view, "#session-elapsed")
    end
  end
end
