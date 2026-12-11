defmodule JosephWeb.AppMenuTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler

  # The classes of the first element the selector finds.
  defp classes(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("class")
    |> List.first()
    |> String.split()
  end

  defp write(id, front_matter) do
    {:ok, _schedule} = Schedules.write(id, "---\n#{front_matter}\n---\nDo the thing.\n")
    Scheduler.plan()
  end

  describe "the header on a phone" do
    test "has the menu button, which controls the menu", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#nav-menu[aria-controls='app-menu'][aria-expanded='false'][aria-label='Menu']"
             )

      assert "sm:hidden" in classes(view, "#nav-menu")

      # It opens the menu in the browser, and puts the focus in it.
      click = view |> element("#nav-menu") |> render() |> LazyHTML.from_fragment()
      [js] = LazyHTML.attribute(click, "phx-click")
      assert js =~ "#app-menu"
      assert js =~ "data-open"
      assert js =~ "#app-menu-close"
    end

    test "keeps only the server's meters, the usage button and the page's own", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      # Moved to the menu: shown from the sm width up only.
      for id <- ~w(nav-home nav-schedules nav-memory nav-settings) do
        classes = classes(view, "##{id}")
        assert "hidden" in classes, "##{id} should be hidden on a phone"
        assert Enum.any?(classes, &String.starts_with?(&1, "sm:")), "##{id} should show from sm"
      end

      # Kept at every width.
      for id <- ~w(nav-server-status nav-usage tasks-open) do
        refute "hidden" in classes(view, "##{id}"), "##{id} should show on a phone"
      end
    end
  end

  describe "the menu" do
    test "is a modal dialog, closed at first, with a close button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(
               view,
               "#app-menu[role='dialog'][aria-modal='true'][aria-label='Menu']"
             )

      assert has_element?(view, "#app-menu-title", "Joseph")
      refute has_element?(view, "#app-menu[data-open]")
      assert has_element?(view, "#app-menu-close[aria-label='Close menu']")
      assert has_element?(view, "#app-menu-backdrop[aria-hidden='true']")
      # Below the sm width only.
      assert "sm:hidden" in classes(view, "#app-menu")
      # Esc closes it, but only while it is open.
      assert has_element?(view, "#app-menu[phx-key='Escape'][data-close]")
    end

    test "links to every page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#app-menu a#menu-home[href='/']", "Home")
      assert has_element?(view, "#app-menu a#menu-schedules[href='/schedules']", "Schedules")
      assert has_element?(view, "#app-menu a#menu-memory[href='/memory']", "Memory")
      assert has_element?(view, "#app-menu a#menu-settings[href='/settings']", "Settings")

      assert has_element?(
               view,
               "#app-menu a#menu-server-status[href='/dashboard/live']",
               "Server status"
             )

      # Every page the router has that needs nothing in its address. A
      # page added later fails here until the menu has it.
      pages =
        JosephWeb.Router
        |> Phoenix.Router.routes()
        |> Enum.filter(&(&1.plug == Phoenix.LiveView.Plug and not String.contains?(&1.path, ":")))
        |> Enum.map(& &1.path)

      assert "/" in pages

      for path <- pages do
        assert has_element?(view, "#app-menu a[href='#{path}']"),
               "the menu has no link to #{path}"
      end
    end

    test "marks the page it is on", %{conn: conn} do
      for {path, id} <- [
            {~p"/", "menu-home"},
            {~p"/schedules", "menu-schedules"},
            {~p"/memory", "menu-memory"},
            {~p"/settings", "menu-settings"}
          ] do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, "##{id}[aria-current='page']")

        current = view |> element("#app-menu") |> render() |> LazyHTML.from_fragment()
        assert current |> LazyHTML.query("[aria-current]") |> Enum.count() == 1
      end
    end
  end

  describe "the menu's schedules link" do
    setup do
      Schedules.reload()

      on_exit(fn ->
        File.rm_rf!(Paths.get(:vault))
        Schedules.reload()
      end)

      :ok
    end

    test "shows the next schedule and its countdown, as the header does", %{conn: conn} do
      write("resume-pr91-review", "every: 35m")
      write("nightly", "every: 6h")

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#menu-schedules #menu-schedules-name", "resume-pr91-review")
      assert has_element?(view, "#menu-schedules-countdown", "in 35 min")
      # A screen reader hears the words in full.
      assert has_element?(view, "#menu-schedules-next .sr-only", "in 35 minutes")
      # The same schedule as the header's.
      assert has_element?(view, "#nav-schedules-name", "resume-pr91-review")
    end

    test "is the name alone when nothing is to come", %{conn: conn} do
      write("paused", "every: 35m\npaused: true")

      {:ok, view, _html} = live(conn, ~p"/memory")

      assert has_element?(view, "#menu-schedules[href='/schedules']", "Schedules")
      refute has_element?(view, "#menu-schedules-next")
    end

    test "follows a change to the schedules without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      refute has_element?(view, "#menu-schedules-next")

      write("resume-pr91-review", "every: 2h")

      # The page hands the change on with send_update/2, a message of its
      # own, so the first render may be from before it.
      render(view)
      assert has_element?(view, "#menu-schedules-countdown", "in 2 h")
      assert has_element?(view, "#nav-schedules-countdown", "in 2 h")

      {:ok, _} = Schedules.set("resume-pr91-review", "paused", true)
      Scheduler.plan()

      render(view)
      refute has_element?(view, "#menu-schedules-next")
    end
  end
end
