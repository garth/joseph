defmodule JosephWeb.SchedulesLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Auth
  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Zone

  import Joseph.VaultHelpers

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
    schedule
  end

  defp from(conn, zone), do: put_connect_params(conn, %{"time_zone" => zone})

  defp count(html, part), do: length(String.split(html, part)) - 1

  describe "the browser's time zone" do
    test "is taken from the connect params and kept with the device",
         %{conn: conn, device: device} do
      assert Auth.time_zone(device.id) == nil

      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      assert Auth.time_zone(device.id) == "America/Toronto"
      assert has_element?(view, "#viewer-zone", "America/Toronto")
    end

    test "is taken on every page, not only this one", %{conn: conn, device: device} do
      {:ok, _view, _html} = conn |> from("Europe/Paris") |> live(~p"/settings")
      assert Auth.time_zone(device.id) == "Europe/Paris"
    end

    test "is taken again when the page says it has changed", %{conn: conn, device: device} do
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      view
      |> element("#app")
      |> render_hook("visibility", %{"visible" => true, "time_zone" => "Europe/Lisbon"})

      assert Auth.time_zone(device.id) == "Europe/Lisbon"
    end

    test "is left as it was when the browser sends something that is no zone",
         %{conn: conn, device: device} do
      {:ok, _view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      for bad <- ["<script>", "-05:00", "", nil, 5] do
        {:ok, view, _html} = conn |> from(bad) |> live(~p"/schedules")
        assert Auth.time_zone(device.id) == "America/Toronto"

        # The page still works, and so does the event that carries it.
        view
        |> element("#app")
        |> render_hook("visibility", %{"visible" => true, "time_zone" => bad})

        assert has_element?(view, "#schedules")
      end

      assert Auth.time_zone(device.id) == "America/Toronto"
    end

    test "is not needed for the page to open", %{conn: conn, device: device} do
      {:ok, view, _html} = live(conn, ~p"/schedules")
      assert has_element?(view, "#schedules-empty")
      assert Auth.time_zone(device.id) == nil
    end
  end

  describe "the list" do
    test "names each schedule's zone, and gives the time there when it is not the viewer's",
         %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      write("local", ~s(when: "0 7 * * *"\ntz: America/Toronto))
      write("often", "every: 30m")

      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      assert has_element?(view, "#schedule-evening-zone", "Europe/London")
      # The instant goes out in UTC for the browser to put in its own zone.
      assert has_element?(view, "time#schedule-evening-next-at[phx-hook=LocalTime][datetime$=Z]")
      assert has_element?(view, "#schedule-evening-next-there", ~r/21:00 (GMT|BST) there/)

      assert has_element?(view, "#schedule-local-zone", "America/Toronto")
      refute has_element?(view, "#schedule-local-next-there")

      refute has_element?(view, "#schedule-often-zone")
      refute has_element?(view, "#schedule-often-zone-form")
      assert has_element?(view, "time#schedule-often-next-at")
    end

    test "changes a schedule's zone, and refuses a name that is no zone", %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      view
      |> form("#schedule-evening-zone-form", zone: %{tz: "Mars/Olympus"})
      |> render_submit()

      assert Schedules.get("evening").tz == "Europe/London"

      view
      |> form("#schedule-evening-zone-form", zone: %{tz: "Australia/Sydney"})
      |> render_submit()

      assert %{tz: "Australia/Sydney", trigger: {:cron, "0 21 * * *"}} = Schedules.get("evening")
      assert has_element?(view, "#schedule-evening-zone", "Australia/Sydney")
      assert has_element?(view, "#schedule-evening-next-there", ~r/21:00 AE[DS]T there/)

      # The button that offers the viewer's own zone.
      view |> element("#schedule-evening-zone-mine") |> render_click()
      assert Schedules.get("evening").tz == "America/Toronto"
      refute has_element?(view, "#schedule-evening-next-there")
    end

    test "offers the zones as one list for the page, searched from each card", %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      write("morning", ~s(when: "0 7 * * *"\ntz: America/Toronto))
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      # One list, whichever number of cards there are, with every zone the
      # server takes and its offset.
      assert view |> element("datalist#time-zones") |> render() |> count("<option") ==
               length(Zone.names())

      assert has_element?(view, ~s(#time-zones option[value="America/New_York"][label^="UTC-0"]))

      for id <- ["evening", "morning"] do
        assert has_element?(
                 view,
                 ~s(#schedule-#{id}-zone-picker[phx-hook=ZonePicker][data-zones=time-zones])
               )

        assert has_element?(
                 view,
                 ~s(input#schedule-#{id}-zone-input[role=combobox][aria-controls=schedule-#{id}-zone-options])
               )
      end

      assert has_element?(view, "#schedule-evening-zone-input[value='Europe/London']")

      # A name picked from the list, here one of the database's links.
      view
      |> form("#schedule-evening-zone-form", zone: %{tz: "US/Pacific"})
      |> render_submit()

      assert Schedules.get("evening").tz == "US/Pacific"
      assert has_element?(view, "#schedule-evening-zone-input[value='US/Pacific']")
    end

    test "refuses a zone that is not in the list, sent by hand", %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      {:ok, view, _html} = conn |> from("America/Toronto") |> live(~p"/schedules")

      for bad <- ["new york", "america/new_york", "Mars/Olympus", ""] do
        html = render_submit(view, "set_zone", %{"zone" => %{"id" => "evening", "tz" => bad}})
        assert html =~ "is not a time zone"
        assert Schedules.get("evening").tz == "Europe/London"
      end
    end

    test "shows the model and effort a schedule's tasks run with", %{conn: conn} do
      write("chosen", "every: 1d\nmodel: opus\neffort: high")
      write("plain", "every: 1d")
      write("remind", "every: 1d\naction: send-to-session\nsession: coordinator")
      {:ok, view, _html} = live(conn, ~p"/schedules")

      assert has_element?(view, "#schedule-chosen-model", "model opus")
      assert has_element?(view, "#schedule-chosen-effort", "effort high")
      assert has_element?(view, "#schedule-plain-model", "the configured model")
      assert has_element?(view, "#schedule-plain-effort", "the configured effort")
      refute has_element?(view, "#schedule-remind-settings")
    end

    test "says when each schedule fires in words, with its expression beside them",
         %{conn: conn} do
      write("weekly", ~s(when: "30 7 * * 1"\ntz: Europe/London))
      write("often", "every: 6h")
      write("once", ~s(at: "2027-01-01T09:00:00"\ntz: Europe/London))
      write("odd", ~s(when: "*/7 * * * *"\ntz: Europe/London))
      {:ok, view, _html} = live(conn, ~p"/schedules")

      assert has_element?(
               view,
               ~s(#schedule-weekly-when[title="30 7 * * 1"]),
               "Every Monday at 07:30"
             )

      assert has_element?(view, "#schedule-weekly-raw", "30 7 * * 1")
      assert has_element?(view, "#schedule-weekly-zone", "Europe/London")

      assert has_element?(view, ~s(#schedule-often-when[title="every 6h"]), "Every 6 hours")
      assert has_element?(view, "#schedule-often-raw", "every 6h")

      assert has_element?(view, "#schedule-once-when", "Once on Fri 1 Jan 2027 at 09:00")
      assert has_element?(view, "#schedule-once-raw", "once at 2027-01-01T09:00:00")

      # One the words do not cover is shown as its expression, once.
      assert has_element?(view, "code#schedule-odd-when", "*/7 * * * *")
      refute has_element?(view, "#schedule-odd-raw")
    end

    test "pauses and resumes", %{conn: conn} do
      write("evening", ~s(when: "0 21 * * *"\ntz: Europe/London))
      {:ok, view, _html} = live(conn, ~p"/schedules")

      view |> element("#schedule-evening-pause") |> render_click()
      assert Schedules.get("evening").paused
      assert has_element?(view, "#schedule-evening-paused")
      refute has_element?(view, "#schedule-evening-next-at")

      view |> element("#schedule-evening-pause") |> render_click()
      refute Schedules.get("evening").paused
      assert has_element?(view, "#schedule-evening-next-at")
    end

    test "shows files that are not schedules", %{conn: conn} do
      dir = Path.join(Paths.get(:vault), "schedules")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "lost.md"), "---\nevery: 1h\ntz: Atlantis/Capital\n---\nGo.\n")
      Schedules.reload()

      {:ok, view, _html} = live(conn, ~p"/schedules")
      assert has_element?(view, "#schedule-problems", "lost.md")
    end

    test "is linked from the header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#nav-schedules")
    end
  end

  describe "a schedule's lane" do
    # The page only asks which mode a repository has, so no checkout is needed.
    defp repos(mode) do
      Application.put_env(:joseph, :repos, %{"app" => %{path: "/nowhere/app", mode: mode}})
    end

    setup do
      repos("mixed")
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)
    end

    test "is shown, named or left to the repository's mode", %{conn: conn} do
      write("log", "every: 1h\nworkspace: { type: repo, repo: app, lane: direct }")
      write("deps", "every: 1h\nworkspace: { type: repo, repo: app }")
      write("notes", "every: 1h\nworkspace: { type: scratch }")

      {:ok, view, _html} = live(conn, ~p"/schedules")

      assert has_element?(view, "#schedule-log-workspace", "direct lane")

      assert has_element?(
               view,
               "#schedule-deps-workspace",
               "branch lane, as the repository's mode"
             )

      refute has_element?(view, "#schedule-notes-workspace")
      refute has_element?(view, "#schedule-notes-lane-form")
      refute has_element?(view, "#schedule-log-invalid")
    end

    test "can be changed, and a lane the mode does not allow is refused", %{conn: conn} do
      write("deps", "every: 1h\nworkspace: { type: repo, repo: app }")
      {:ok, view, _html} = live(conn, ~p"/schedules")

      view |> form("#schedule-deps-lane-form", lane: %{lane: "direct"}) |> render_submit()
      assert Schedules.get("deps").workspace == %{type: "repo", repo: "app", lane: "direct"}
      assert has_element?(view, "#schedule-deps-workspace", "direct lane")

      view |> form("#schedule-deps-lane-form", lane: %{lane: ""}) |> render_submit()
      assert Schedules.get("deps").workspace == %{type: "repo", repo: "app"}

      repos("branch")
      # In a repository with one lane there is nothing to choose.
      {:ok, view, _html} = live(conn, ~p"/schedules")
      refute has_element?(view, "#schedule-deps-lane-form")

      render_submit(view, "set_lane", %{"lane" => %{"id" => "deps", "lane" => "direct"}})
      assert Schedules.get("deps").workspace == %{type: "repo", repo: "app"}
    end

    test "is marked when the repository's mode no longer allows it, and can be taken off",
         %{conn: conn} do
      write("log", "every: 1h\nworkspace: { type: repo, repo: app, lane: direct }")
      repos("branch")

      {:ok, view, _html} = live(conn, ~p"/schedules")

      assert has_element?(view, "#schedule-log-invalid")

      assert has_element?(
               view,
               "#schedule-log-problem",
               "the repository app is in git mode branch"
             )

      view |> form("#schedule-log-lane-form", lane: %{lane: ""}) |> render_submit()

      refute has_element?(view, "#schedule-log-invalid")
      refute has_element?(view, "#schedule-log-problem")
      assert has_element?(view, "#schedule-log-workspace", "branch lane")
    end
  end
end
