defmodule JosephWeb.SchedulesPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import JosephWeb.OverlayHelpers
  import Joseph.VaultHelpers

  alias Joseph.Auth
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

  defp write(id, front_matter, prompt \\ "Do the thing.") do
    {:ok, schedule} = Schedules.write(id, "---\n#{front_matter}\n---\n#{prompt}\n")
    Scheduler.plan()
    schedule
  end

  defp from(conn, zone), do: put_connect_params(conn, %{"time_zone" => zone})

  defp toggle(view) do
    view |> element("#nav-schedules") |> render_click()
    render(view)
    view
  end

  defp show(view, id) do
    push_to(view, "#schedules-menu", "show", %{"id" => id})
    view
  end

  # The mixed mode leaves a schedule a choice of lane; the overlay only
  # asks which mode a repository has, so no checkout is needed.
  defp repos(mode) do
    Application.put_env(:joseph, :repos, %{"app" => %{path: "/nowhere/app", mode: mode}})
  end

  test "the next-schedule button opens and closes it on every page", %{conn: conn} do
    write("nightly", "every: 6h")

    for path <- [~p"/", ~p"/memory"] do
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

  describe "the old Schedules page" do
    test "redirects to the overlay, keeping a schedule", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/schedules")) == "/?schedules=1"

      assert redirected_to(get(conn, ~p"/schedules?schedule=nightly&x=1")) ==
               "/?schedules=1&schedule=nightly"
    end

    test "schedule=<id> opens that schedule", %{conn: conn} do
      write("nightly", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/?schedules=1&schedule=nightly")
      render(view)

      assert text(view, "schedules", "#schedules-summary") == "nightly"
      assert found?(view, "schedules", "#schedules-detail")
    end

    test "nothing links to it any more", %{conn: conn} do
      write("nightly", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/?schedules=1")
      render(view)
      refute found?(view, "schedules", "a[href^='/schedules']")
      refute has_element?(view, "a[href^='/schedules']")
    end
  end

  describe "the list" do
    test "has each schedule with when it runs, next and last run", %{conn: conn} do
      write("weekly-report", "when: \"30 7 * * 1\"\ntz: Europe/London")
      write("nightly", "every: 6h\npaused: true")

      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/")
      toggle(view)

      assert text(view, "schedules", "#schedules-summary") ==
               "2 schedules, 1 paused, times in America/Toronto"

      row = "#schedules-item-weekly-report"
      assert text(view, "schedules", "#{row}-when") == "Every Monday at 07:30"
      assert found?(view, "schedules", ~s(#{row}-when[title="30 7 * * 1"]))
      assert found?(view, "schedules", "#{row}-next-at")
      assert text(view, "schedules", "#{row}-last") =~ "not yet"
      refute found?(view, "schedules", "#{row}-paused")
      assert text(view, "schedules", "#{row}-pause") == "Pause"
      assert found?(view, "schedules", ~s(button#{row}-open))

      assert found?(view, "schedules", "#schedules-item-nightly-paused")
      assert text(view, "schedules", "#schedules-item-nightly-next") =~ "not while paused"
      assert text(view, "schedules", "#schedules-item-nightly-pause") == "Resume"
      refute found?(view, "schedules", "#schedules-back")
    end

    test "names a schedule's zone only when it is not the browser's, with the time there",
         %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      write("local", ~s(when: "0 7 * * *"\ntz: America/Toronto))
      write("often", "every: 30m")

      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/")
      toggle(view)

      assert text(view, "schedules", "#schedules-item-evening-zone") =~ "Europe/London"

      # The instant goes out in UTC for the browser to put in its own zone.
      assert found?(
               view,
               "schedules",
               "time#schedules-item-evening-next-at[phx-hook=LocalTime][datetime$=Z]"
             )

      assert text(view, "schedules", "#schedules-item-evening-next-there") =~
               ~r/21:00 (GMT|BST) there/

      refute found?(view, "schedules", "#schedules-item-local-zone")
      refute found?(view, "schedules", "#schedules-item-local-next-there")
      refute found?(view, "schedules", "#schedules-item-often-zone")
      assert found?(view, "schedules", "time#schedules-item-often-next-at")

      # Nothing changes a zone.
      refute found?(view, "schedules", "input")
      refute found?(view, "schedules", "form")
    end

    test "names every zone when the browser has not said its own", %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      assert text(view, "schedules", "#schedules-summary") == "1 schedule"
      assert text(view, "schedules", "#schedules-item-evening-zone") =~ "Europe/London"
    end

    test "says when each schedule fires in words, or as its expression", %{conn: conn} do
      write("weekly", ~s(when: "30 7 * * 1"\ntz: Europe/London))
      write("often", "every: 6h")
      write("once", ~s(at: "2027-01-01T09:00:00"\ntz: Europe/London))
      write("odd", ~s(when: "*/7 * * * *"\ntz: Europe/London))
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      assert text(view, "schedules", "#schedules-item-weekly-when") == "Every Monday at 07:30"
      assert text(view, "schedules", "#schedules-item-often-when") == "Every 6 hours"

      assert text(view, "schedules", "#schedules-item-once-when") ==
               "Once on Fri 1 Jan 2027 at 09:00"

      assert found?(view, "schedules", "code#schedules-item-odd-when")
      assert text(view, "schedules", "#schedules-item-odd-when") == "*/7 * * * *"
    end

    test "pauses and resumes a schedule", %{conn: conn} do
      write("nightly", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "true"})
      assert Schedules.get("nightly").paused
      assert text(view, "schedules", "#schedules-status") == "nightly is paused."
      assert found?(view, "schedules", "#schedules-item-nightly-paused")
      refute found?(view, "schedules", "#schedules-item-nightly-next-at")

      push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "false"})
      refute Schedules.get("nightly").paused
      assert text(view, "schedules", "#schedules-status") == "nightly runs again."
      assert found?(view, "schedules", "#schedules-item-nightly-next-at")

      push_to(view, "#schedules-menu", "pause", %{"id" => "gone", "paused" => "true"})
      assert text(view, "schedules", "#schedules-status") == "gone is no longer there."
      assert found?(view, "schedules", ~s(#schedules-status[data-tone="error"]))
    end

    test "shows a schedule that cannot run, and each file not in use with why",
         %{conn: conn} do
      repos("mixed")
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)
      write("fixer", "every: 1h\nworkspace: { type: repo, repo: app, lane: direct }")
      repos("branch")

      dir = Path.join(Paths.get(:vault), "schedules")
      File.write!(Path.join(dir, "broken.md"), "---\nevery: 1h\ntz: Atlantis/Capital\n---\nGo.\n")
      Schedules.reload()

      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      assert found?(view, "schedules", "#schedules-item-fixer-invalid")

      assert text(view, "schedules", "#schedules-item-fixer-problem") =~
               "the repository app is in git mode branch"

      assert text(view, "schedules", "#schedules-problems") =~ "1 file in the schedules folder"
      assert text(view, "schedules", "#schedules-problem-broken-md") =~ "broken.md"
      assert text(view, "schedules", "#schedules-problem-broken-md") =~ "Atlantis/Capital"
    end

    test "follows a change to the schedules while it is open", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      assert found?(view, "schedules", "#schedules-none")

      # A file written by hand, with no plan for the scheduler: the store's
      # broadcast alone redraws it.
      {:ok, _} = Schedules.write("nightly", "---\nevery: 6h\n---\nGo.\n")
      render(view)
      assert found?(view, "schedules", "#schedules-item-nightly")

      Schedules.delete("nightly")
      render(view)
      assert found?(view, "schedules", "#schedules-none")
    end

    test "is empty when there are none", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      assert text(view, "schedules", "#schedules-summary") == "No schedules"
      assert found?(view, "schedules", "#schedules-none")
    end
  end

  describe "a schedule in the detail view" do
    test "opens from its row, and Back and Esc go back to the list", %{conn: conn} do
      write("nightly", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      html = view |> panel("schedules") |> LazyHTML.query("#schedules-item-nightly-open")
      assert LazyHTML.attribute(html, "phx-click") |> hd() =~ "show"

      show(view, "nightly")
      assert text(view, "schedules", "#schedules-summary") == "nightly"
      assert found?(view, "schedules", "#schedules-detail")
      refute found?(view, "schedules", "#schedules-list")

      assert found?(
               view,
               "schedules",
               ~s(button#schedules-back[aria-label="Back to the list"][phx-hook="OverlayBack"][data-return="schedules-item-nightly-open"])
             )

      push_to(view, "#schedules-menu", "back", %{"from" => "Back to the list"})
      assert found?(view, "schedules", "#schedules-list")
      refute found?(view, "schedules", "#schedules-back")

      # A second Back from the step already left goes no further.
      push_to(view, "#schedules-menu", "back", %{"from" => "Back to the list"})
      assert found?(view, "schedules", "#schedules-panel")

      # Esc goes back a step from a schedule, and closes from the list.
      show(view, "nightly")
      view |> element("#schedules-menu") |> render_keydown(%{"key" => "Escape"})
      assert found?(view, "schedules", "#schedules-list")
      view |> element("#schedules-menu") |> render_keydown(%{"key" => "Escape"})
      refute found?(view, "schedules", "#schedules-panel")
    end

    test "shows everything about it, and the whole prompt", %{conn: conn} do
      repos("mixed")
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)

      prompt = Enum.map_join(1..8, "\n\n", &"Paragraph #{&1} of the brief.")

      write(
        "deps",
        ~s(when: "30 7 * * 1"\ntz: Europe/London\nworkspace: { type: repo, repo: app, lane: direct }\n) <>
          "harness: claude-code\nmodel: opus\neffort: high\noverlap: queue\nmissed: run-all\nreport: interrupt",
        prompt
      )

      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/")
      toggle(view)
      show(view, "deps")

      d = "#schedules-detail"
      assert text(view, "schedules", "#{d}-when") == "Every Monday at 07:30"
      assert text(view, "schedules", "#{d}-raw") == "30 7 * * 1"
      assert text(view, "schedules", "#{d}-zone") =~ "Europe/London"
      assert text(view, "schedules", "#{d}-next-there") =~ "there"
      assert text(view, "schedules", "#{d}-workspace") == "app, direct lane"
      assert text(view, "schedules", "#{d}-harness") == "claude-code"
      assert text(view, "schedules", "#{d}-model") == "model opus"
      assert text(view, "schedules", "#{d}-effort") == "effort high"
      assert text(view, "schedules", "#{d}-report") == "interrupt"
      assert text(view, "schedules", "#{d}-overlap") =~ "queue"
      assert text(view, "schedules", "#{d}-missed") =~ "run-all"
      assert text(view, "schedules", "#{d}-prompt") =~ "Paragraph 1 of the brief."
      assert text(view, "schedules", "#{d}-prompt") =~ "Paragraph 8 of the brief."
      refute found?(view, "schedules", "#{d}-session")

      # No control for a zone or a lane: the user asks Joseph.
      refute found?(view, "schedules", "form")
      assert text(view, "schedules", "#schedules-detail-ask") =~ "ask Joseph"
    end

    test "shows the settings a plain schedule leaves to the defaults", %{conn: conn} do
      repos("mixed")
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)
      write("plain", "every: 1d")
      write("deps", "every: 1h\nworkspace: { type: repo, repo: app }")
      write("remind", "every: 1d\naction: send-to-session\nsession: coordinator")
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      show(view, "plain")
      d = "#schedules-detail"
      assert text(view, "schedules", "#{d}-raw") == "every 1d"
      refute found?(view, "schedules", "#{d}-zone")
      assert text(view, "schedules", "#{d}-workspace") =~ "delegation policy"
      assert text(view, "schedules", "#{d}-harness") == "the policy's harness"
      assert text(view, "schedules", "#{d}-model") == "the configured model"
      assert text(view, "schedules", "#{d}-effort") == "the configured effort"
      assert text(view, "schedules", "#{d}-report") == "digest"
      assert text(view, "schedules", "#{d}-overlap") =~ "skip"
      assert text(view, "schedules", "#{d}-missed") =~ "run-once"

      show(view, "deps")

      assert text(view, "schedules", "#{d}-workspace") ==
               "app, branch lane, as the repository's mode has it"

      show(view, "remind")
      assert text(view, "schedules", "#{d}-session") =~ "coordinator"
      refute found?(view, "schedules", "#{d}-settings")
      refute found?(view, "schedules", "#{d}-workspace")
    end

    test "pauses, resumes and deletes it, asking first", %{conn: conn} do
      write("nightly", "every: 6h")
      write("other", "every: 1h")
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      show(view, "nightly")

      push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "true"})
      assert found?(view, "schedules", "#schedules-detail-paused")
      assert text(view, "schedules", "#schedules-detail-pause") == "Resume"
      assert text(view, "schedules", "#schedules-status") == "nightly is paused."
      push_to(view, "#schedules-menu", "pause", %{"id" => "nightly", "paused" => "false"})
      refute found?(view, "schedules", "#schedules-detail-paused")

      assert found?(
               view,
               "schedules",
               ~s(button#schedules-detail-delete[data-confirm][data-confirm-action="Delete"][data-confirm-tone="danger"])
             )

      push_to(view, "#schedules-menu", "delete", %{"id" => "nightly"})
      assert Schedules.get("nightly") == nil
      assert text(view, "schedules", "#schedules-status") == "Deleted nightly."
      assert found?(view, "schedules", "#schedules-list")
      refute found?(view, "schedules", "#schedules-item-nightly")
      assert found?(view, "schedules", "#schedules-item-other")

      push_to(view, "#schedules-menu", "delete", %{"id" => "nightly"})
      assert text(view, "schedules", "#schedules-status") == "nightly is no longer there."
    end

    test "says so when the schedule shown goes away", %{conn: conn} do
      write("nightly", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      show(view, "nightly")

      Schedules.delete("nightly")
      render(view)
      assert text(view, "schedules", "#schedules-missing") =~ "nightly"
      assert found?(view, "schedules", "#schedules-back")

      # One that never was, or a name that is no id, shows the list.
      show(view, "../etc")
      assert found?(view, "schedules", "#schedules-list-view")
    end
  end

  describe "the browser's time zone" do
    test "is taken from the connect params and kept with the device",
         %{conn: conn, device: device} do
      assert Auth.time_zone(device.id) == nil
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/")
      assert Auth.time_zone(device.id) == "America/Toronto"

      toggle(view)
      assert text(view, "schedules", "#schedules-summary") =~ "times in America/Toronto"
    end

    test "is taken on every page, not only this one", %{conn: conn, device: device} do
      {:ok, _view, _html} = conn |> from("Europe/Paris") |> live(~p"/memory")
      assert Auth.time_zone(device.id) == "Europe/Paris"
    end

    test "is taken again when the page says it has changed", %{conn: conn, device: device} do
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/")

      view
      |> element("#app")
      |> render_hook("visibility", %{"visible" => true, "time_zone" => "Europe/Lisbon"})

      assert Auth.time_zone(device.id) == "Europe/Lisbon"
    end

    test "is left as it was when the browser sends something that is no zone",
         %{conn: conn, device: device} do
      {:ok, _view, _html} = conn |> from("America/Toronto") |> live(~p"/")

      for bad <- ["<script>", "-05:00", "", nil, 5] do
        {:ok, view, _html} = conn |> from(bad) |> live(~p"/?schedules=1")
        assert Auth.time_zone(device.id) == "America/Toronto"

        # The page still works, and so does the event that carries it.
        view
        |> element("#app")
        |> render_hook("visibility", %{"visible" => true, "time_zone" => bad})

        assert found?(view, "schedules", "#schedules-panel")
      end

      assert Auth.time_zone(device.id) == "America/Toronto"
    end

    test "is not needed for the overlay to open", %{conn: conn, device: device} do
      {:ok, view, _html} = live(conn, ~p"/?schedules=1")
      render(view)
      assert found?(view, "schedules", "#schedules-none")
      assert Auth.time_zone(device.id) == nil
    end
  end
end
