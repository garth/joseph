defmodule JosephWeb.AppMenuTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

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
      for id <- ~w(nav-schedules memories-toggle history-toggle workspaces-toggle nav-settings) do
        classes = classes(view, "##{id}")
        assert "hidden" in classes, "##{id} should be hidden on a phone"
        assert Enum.any?(classes, &String.starts_with?(&1, "sm:")), "##{id} should show from sm"
      end

      # The Joseph icon stays on a phone, as the way back to the conversation.
      refute "hidden" in classes(view, "#nav-home")
      assert has_element?(view, "#nav-home[href='/'][aria-label='Joseph, back to conversation']")
      assert "hidden" in classes(view, "#nav-home span")

      # Kept at every width.
      for id <- ~w(nav-server-status nav-usage tasks-open) do
        refute "hidden" in classes(view, "##{id}"), "##{id} should show on a phone"
      end
    end
  end

  # The JS commands an element runs on a click, as the names of its operations.
  defp commands(view, selector) do
    [js] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("phx-click")

    Phoenix.json_library().decode!(js)
  end

  defp closes?(commands) do
    Enum.any?(
      commands,
      &match?(["remove_attr", %{"attr" => "data-open", "to" => "#app-menu"}], &1)
    ) and
      Enum.any?(
        commands,
        &match?(["set_attr", %{"attr" => ["aria-expanded", "false"], "to" => "#nav-menu"}], &1)
      ) and Enum.any?(commands, &match?(["pop_focus", _], &1))
  end

  describe "opening and closing" do
    test "the menu button sets data-open and aria-expanded, and takes the focus in", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/memory")
      commands = commands(view, "#nav-menu")

      assert Enum.any?(
               commands,
               &match?(["set_attr", %{"attr" => ["data-open", "true"], "to" => "#app-menu"}], &1)
             )

      assert Enum.any?(
               commands,
               &match?(
                 ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#nav-menu"}],
                 &1
               )
             )

      assert Enum.any?(commands, &match?(["push_focus", %{"to" => "#nav-menu"}], &1))
      assert Enum.any?(commands, &match?(["focus", %{"to" => "#app-menu-close"}], &1))
    end

    test "the scrim, the close button and every link close it and flip aria-expanded back",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/memory")

      for selector <-
            ["#app-menu-backdrop", "#app-menu-close"] ++
              ~w(#menu-home #menu-schedules #menu-memory #menu-settings #menu-server-status) do
        assert closes?(commands(view, selector)), "#{selector} does not close the menu"
      end
    end

    test "the menu has the hook that closes it when the window grows to sm", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#app-menu-backdrop[phx-hook='AppMenu']")
    end
  end

  describe "the Joseph icon in the header" do
    test "links home from every page and marks the conversation", %{conn: conn} do
      for path <- [~p"/", ~p"/schedules", ~p"/memory", ~p"/settings"] do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, "#nav-home[href='/']")
        assert has_element?(view, "#nav-home[aria-current='page']") == (path == ~p"/")
      end
    end
  end

  describe "the menu" do
    test "is a modal dialog, closed at first, with a close button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(
               view,
               "#app-menu[role='dialog'][aria-modal='true'][aria-labelledby='app-menu-title']"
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
      assert has_element?(view, "#app-menu a#menu-settings[href='/settings']", "Settings")

      # Schedules, Memory, Workspaces and History open their overlays.
      for {item, overlay} <- [
            {"menu-schedules", "schedules-menu"},
            {"menu-memory", "memories-menu"},
            {"menu-workspaces", "workspaces-menu"},
            {"menu-history", "history-menu"}
          ] do
        html = view |> element("#app-menu button##{item}[aria-haspopup='dialog']") |> render()
        assert html =~ "&quot;event&quot;:&quot;open&quot;", "##{item} does not open an overlay"
        assert html =~ "##{overlay}"
      end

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

      # A page whose menu item opens an overlay is linked from the overlay.
      through_overlay = %{"/schedules" => "schedules", "/memory" => "memories"}

      for path <- pages do
        case through_overlay[path] do
          nil ->
            assert has_element?(view, "#app-menu a[href='#{path}']"),
                   "the menu has no link to #{path}"

          name ->
            view |> with_target("##{name}-menu") |> render_click("open", %{})

            overlay =
              view
              |> element("##{name}-portal")
              |> render()
              |> String.replace(~r{</?template[^>]*>}, "")
              |> LazyHTML.from_fragment()

            assert overlay |> LazyHTML.query("a[href='#{path}']") |> Enum.any?(),
                   "the #{name} overlay has no link to #{path}"
        end
      end
    end

    test "marks the page it is on", %{conn: conn} do
      for {path, id} <- [
            {~p"/", "menu-home"},
            {~p"/settings", "menu-settings"}
          ] do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, "##{id}[aria-current='page']")

        current = view |> element("#app-menu") |> render() |> LazyHTML.from_fragment()
        assert current |> LazyHTML.query("[aria-current]") |> Enum.count() == 1
      end
    end
  end

  defp send_tick(view, id) do
    Phoenix.LiveView.send_update(view.pid, JosephWeb.NextScheduleComponent, id: id, tick: true)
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

    test "the header's timer refreshes the menu's row, which has no timer of its own",
         %{conn: conn} do
      write("first", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#menu-schedules-name", "first")

      # Change what is read without telling the page, then run the header's
      # timer message alone: both rows move to what it reads.
      write("second", "every: 35m")
      send_tick(view, "next-schedule")
      render(view)

      assert has_element?(view, "#nav-schedules-name", "second")
      assert has_element?(view, "#menu-schedules-name", "second")
    end

    test "a tick for the menu's own id does nothing but update it, and does not crash",
         %{conn: conn} do
      write("first", "every: 6h")
      {:ok, view, _html} = live(conn, ~p"/")
      send_tick(view, "menu-next-schedule")
      assert render(view) =~ "menu-schedules"
      assert Process.alive?(view.pid)
    end

    test "is the name alone when nothing is to come", %{conn: conn} do
      write("paused", "every: 35m\npaused: true")

      {:ok, view, _html} = live(conn, ~p"/memory")

      assert has_element?(view, "button#menu-schedules", "Schedules")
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
