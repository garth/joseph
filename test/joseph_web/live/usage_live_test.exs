defmodule JosephWeb.UsageLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Repo
  alias Joseph.Usage
  alias Joseph.Usage.Hit

  defp reading(attrs) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        key: "seven_day",
        label: "Weekly",
        window_minutes: 10_080,
        used_percent: 65.0,
        resets_at: DateTime.add(now, 2, :day),
        observed_at: DateTime.add(now, -5, :minute),
        source: "status_line"
      },
      Map.new(attrs)
    )
  end

  test "the header links to the page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#nav-usage[href='/usage']")
  end

  test "a harness with no figures says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-claude-code")
    assert has_element?(view, "#usage-claude-code-empty")
    refute has_element?(view, "#usage-sources")
    refute has_element?(view, "#usage-off")
  end

  test "shows each window with a meter, its reset, its age and its source", %{conn: conn} do
    Usage.record("claude-code", [
      reading(plan: "Ultra"),
      reading(
        key: "seven_day:fable",
        label: "Weekly · Fable",
        model: "fable",
        used_percent: 98.1,
        source: "usage_cache"
      ),
      reading(key: "five_hour", label: "5-hour", window_minutes: 300, used_percent: 80.0)
    ])

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-claude-code-plan", "Ultra plan")
    refute has_element?(view, "#usage-claude-code-empty")

    weekly = "#usage-claude-code-seven_day"
    assert has_element?(view, weekly <> "[data-state=current][data-level=normal]")
    assert has_element?(view, weekly <> " [role=meter][aria-valuenow='65']")
    assert has_element?(view, weekly, "65% used")
    assert has_element?(view, weekly, "35% left")
    assert has_element?(view, weekly <> "-resets[phx-hook=LocalTime]")
    assert has_element?(view, weekly, "Seen 5 min ago, from Claude Code's status line")

    assert has_element?(view, "#usage-claude-code-five_hour[data-level=warning]")

    fable = "#usage-claude-code-seven_day-fable"
    assert has_element?(view, fable <> "[data-level=critical]", "98% used")
    assert has_element?(view, fable, "Claude Code's usage cache")

    assert has_element?(view, "#usage-source-status_line")
    assert has_element?(view, "#usage-source-usage_cache")
    refute has_element?(view, "#usage-source-app_server")
  end

  test "a window that has reset since it was seen shows no figure", %{conn: conn} do
    Usage.record("claude-code", [
      reading(
        resets_at: DateTime.add(DateTime.utc_now(), -1, :hour),
        observed_at: DateTime.add(DateTime.utc_now(), -2, :hour)
      )
    ])

    {:ok, view, _html} = live(conn, ~p"/usage")

    window = "#usage-claude-code-seven_day"
    assert has_element?(view, window <> "[data-state=reset][data-level=unknown]", "Has reset")
    assert has_element?(view, window, "65% used then")

    # A meter must have a value, so the empty bar is not one.
    refute has_element?(view, window <> " [role=meter]")
    assert has_element?(view, window <> "-meter[aria-hidden=true]")
    refute has_element?(view, window <> "-meter[aria-valuemin]")
  end

  test "a window with no known reset counts as reset once it is older than it is long", %{
    conn: conn
  } do
    Usage.record("claude-code", [
      reading(
        key: "five_hour",
        label: "5-hour",
        window_minutes: 300,
        resets_at: nil,
        used_percent: 100.0,
        observed_at: DateTime.add(DateTime.utc_now(), -6, :hour)
      )
    ])

    {:ok, view, _html} = live(conn, ~p"/usage")

    window = "#usage-claude-code-five_hour"
    assert has_element?(view, window <> "[data-state=reset]", "Has reset since the last reading")
    refute has_element?(view, window <> " [role=meter]")
  end

  test "a refresh that fails says so and leaves the figures as they were" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}, refreshing: true}}

    assert {:noreply, socket} =
             JosephWeb.UsageLive.handle_async(:refresh, {:exit, {:busy, :db}}, socket)

    assert socket.assigns.refreshing == false
    assert socket.assigns.flash["error"] =~ "could not be read"
    assert [%{harness: "claude-code"}] = socket.assigns.harnesses
  end

  test "is drawn again when a figure changes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/usage")
    refute has_element?(view, "#usage-codex")

    Usage.record("codex", [
      reading(
        key: "five_hour",
        label: "5-hour",
        used_percent: 12.0,
        source: "app_server",
        plan: "plus"
      )
    ])

    assert has_element?(view, "#usage-codex-five_hour", "12% used")
    assert has_element?(view, "#usage-codex-plan", "Plus plan")
  end

  test "lists the limits hit in the last week, with the task", %{conn: conn} do
    session = Joseph.SessionHelpers.create_session(%{name: "big-refactor"})

    hit =
      Repo.insert!(%Hit{
        harness: "claude-code",
        model: "fable",
        session_id: session.id,
        session_name: "big-refactor",
        error: "rate_limit",
        message: "You've hit your weekly limit",
        limit: "weekly",
        resets_at: DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      })

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-claude-code-hits #usage-hit-#{hit.id}", "big-refactor")
    assert has_element?(view, "#usage-hit-#{hit.id} a[href='/sessions/#{session.id}']")
    assert has_element?(view, "#usage-hit-#{hit.id}", "You've hit your weekly limit")
    assert has_element?(view, "#usage-hit-#{hit.id}-resets", "The weekly limit resets")
  end

  test "refresh reads the sources again", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/usage")

    view |> element("#usage-refresh") |> render_click()
    render_async(view)

    refute has_element?(view, "#usage-refresh[disabled]")
    assert has_element?(view, "#usage-claude-code-empty")
  end

  test "says so when tracking is turned off", %{conn: conn} do
    Application.put_env(:joseph, :usage, interval: nil, enabled: false)
    on_exit(fn -> Application.put_env(:joseph, :usage, interval: nil) end)

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-off")
    assert has_element?(view, "#usage-refresh[disabled]")
  end
end
