defmodule JosephWeb.SchedulesPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import JosephWeb.OverlayHelpers
  import Joseph.VaultHelpers

  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  setup do
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    :ok
  end

  defp write(id, front_matter) do
    {:ok, schedule} = Schedules.write(id, "---\n#{front_matter}\n---\nDo the thing.\n")
    Scheduler.plan()
    schedule
  end

  defp toggle(view) do
    view |> element("#nav-schedules") |> render_click()
    render(view)
    view
  end

  test "the next-schedule button opens and closes it on every page", %{conn: conn} do
    write("nightly", "every: 6h")

    for path <- [~p"/", ~p"/settings", ~p"/schedules"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               ~s(button#nav-schedules[aria-expanded="false"][aria-haspopup="dialog"])
             )

      refute found?(view, "schedules", "#schedules-panel")
      toggle(view)

      assert has_element?(
               view,
               ~s(button#nav-schedules[aria-expanded="true"][aria-controls="schedules-panel"])
             )

      # The shared shell, with the next-schedule button as its anchor and
      # no button of its own.
      assert found?(
               view,
               "schedules",
               ~s(#schedules-scrim.widgets-scrim + #schedules-panel.widgets-panel.overlay-panel.schedules-panel[role="dialog"][aria-labelledby="schedules-title"][data-anchor="nav-schedules"] > #schedules-head + #schedules-body)
             )

      refute has_element?(view, "#schedules-toggle")

      toggle(view)
      refute found?(view, "schedules", "#schedules-panel")
      assert has_element?(view, ~s(button#nav-schedules[aria-expanded="false"]))
    end
  end

  test "Esc and the close button close it, and schedules=1 opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?schedules=1")
    render(view)
    assert found?(view, "schedules", "#schedules-panel")
    assert has_element?(view, ~s(button#nav-schedules[aria-expanded="true"]))

    view |> element("#schedules-menu") |> render_keydown(%{"key" => "Escape"})
    refute found?(view, "schedules", "#schedules-panel")

    toggle(view)
    assert found?(view, "schedules", ~s(#schedules-close[aria-label="Close schedules"]))
    push_to(view, "#schedules-menu", "close")
    refute found?(view, "schedules", "#schedules-panel")
  end

  test "the phone's menu opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    html = view |> element("button#menu-schedules[aria-haspopup='dialog']") |> render()
    assert html =~ "&quot;event&quot;:&quot;open&quot;"
    assert html =~ "#schedules-menu"
  end

  test "lists each schedule with when it runs, its zone, next and last run", %{conn: conn} do
    write("weekly-report", "when: \"30 7 * * 1\"\ntz: Europe/London")
    write("nightly", "every: 6h\npaused: true")

    {:ok, view, _html} =
      conn |> put_connect_params(%{"time_zone" => "America/Toronto"}) |> live(~p"/")

    toggle(view)

    assert text(view, "schedules", "#schedules-summary") ==
             "2 schedules, 1 paused, times in America/Toronto"

    row = "#schedules-item-weekly-report"
    assert text(view, "schedules", "#{row}-when") == "Every Monday at 07:30"
    assert text(view, "schedules", "#{row}-zone") =~ "Europe/London"
    assert found?(view, "schedules", "#{row}-next-at")
    # In a zone that is not the browser's, the time there too.
    assert text(view, "schedules", "#{row}-next-there") =~ "there"
    assert text(view, "schedules", "#{row}-last") =~ "not yet"
    refute found?(view, "schedules", "#{row}-paused")
    assert text(view, "schedules", "#{row}-pause") == "Pause"

    assert found?(
             view,
             "schedules",
             ~s(a#{row}-name[href="/schedules#schedule-weekly-report"])
           )

    assert found?(view, "schedules", "#schedules-item-nightly-paused")
    assert text(view, "schedules", "#schedules-item-nightly-next") =~ "not while paused"
    assert text(view, "schedules", "#schedules-item-nightly-pause") == "Resume"
    assert found?(view, "schedules", ~s(a#schedules-page[href="/schedules"]))
  end

  test "pauses and resumes a schedule", %{conn: conn} do
    write("nightly", "every: 6h")
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "true"})
    assert Schedules.get("nightly").paused
    assert text(view, "schedules", "#schedules-status") == "nightly is paused."
    assert found?(view, "schedules", "#schedules-item-nightly-paused")

    push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "false"})
    refute Schedules.get("nightly").paused
    assert text(view, "schedules", "#schedules-status") == "nightly runs again."

    push_to(view, "#schedules-menu", "pause", %{"id" => "gone", "paused" => "true"})
    assert text(view, "schedules", "#schedules-status") == "gone is no longer there."
  end

  test "shows a schedule that cannot run, and files not in use", %{conn: conn} do
    Application.put_env(:joseph, :repos, %{"app" => %{path: "/nowhere/app", mode: "mixed"}})
    on_exit(fn -> Application.delete_env(:joseph, :repos) end)
    write("fixer", "every: 1h\nworkspace: { type: repo, repo: app, lane: direct }")
    Application.put_env(:joseph, :repos, %{"app" => %{path: "/nowhere/app", mode: "branch"}})

    dir = Path.join(Paths.get(:vault), "schedules")
    File.write!(Path.join(dir, "broken.md"), "---\nevery: 1h\ntz: Atlantis/Capital\n---\nGo.\n")
    Schedules.reload()

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert found?(view, "schedules", "#schedules-item-fixer-invalid")
    assert text(view, "schedules", "#schedules-item-fixer-problem") =~ "Each run will fail"
    assert text(view, "schedules", "#schedules-problems") =~ "broken.md"
  end

  test "follows a change to the schedules while it is open", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "schedules", "#schedules-none")

    write("nightly", "every: 6h")
    render(view)
    assert found?(view, "schedules", "#schedules-item-nightly")
  end

  test "is empty when there are none", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert text(view, "schedules", "#schedules-summary") == "No schedules"
    assert found?(view, "schedules", "#schedules-none")
  end
end
