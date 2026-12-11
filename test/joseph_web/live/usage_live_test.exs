defmodule JosephWeb.UsageLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Repo
  alias Joseph.Usage
  alias Joseph.Usage.Hit

  defp reading(attrs) do
    Map.merge(
      %{
        key: "seven_day",
        label: "Weekly",
        window_minutes: 10_080,
        used_percent: 65.0,
        resets_at: DateTime.add(DateTime.utc_now(), 2, :day)
      },
      Map.new(attrs)
    )
  end

  defp record(harness, source, readings, attrs \\ []) do
    {at, attrs} = Keyword.pop(attrs, :observed_at, DateTime.add(DateTime.utc_now(), -5, :minute))

    Usage.record(
      harness,
      source,
      Map.merge(%{observed_at: at, readings: readings}, Map.new(attrs))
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
    record("claude-code", "status_line", [
      reading([]),
      reading(key: "five_hour", label: "5-hour", window_minutes: 300, used_percent: 80.0)
    ])

    record(
      "claude-code",
      "usage_cache",
      [
        reading([]),
        reading(key: "five_hour", label: "5-hour", window_minutes: 300, used_percent: 80.0),
        reading(
          key: "seven_day:fable",
          label: "Weekly · Fable",
          model: "fable",
          used_percent: 98.1
        )
      ],
      plan: "Ultra",
      observed_at: DateTime.add(DateTime.utc_now(), -10, :minute)
    )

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
    record(
      "claude-code",
      "status_line",
      [reading(resets_at: DateTime.add(DateTime.utc_now(), -1, :hour))],
      observed_at: DateTime.add(DateTime.utc_now(), -2, :hour)
    )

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
    record(
      "codex",
      "app_server",
      [reading(key: "five_hour", label: "5-hour", window_minutes: 300, resets_at: nil)],
      observed_at: DateTime.add(DateTime.utc_now(), -6, :hour)
    )

    {:ok, view, _html} = live(conn, ~p"/usage")

    window = "#usage-codex-five_hour"
    assert has_element?(view, window <> "[data-state=reset]", "Has reset since the last reading")
    refute has_element?(view, window <> " [role=meter]")
  end

  test "a figure with no known reset says it may have reset since", %{conn: conn} do
    record("codex", "app_server", [
      reading(key: "five_hour", label: "5-hour", window_minutes: 300, resets_at: nil)
    ])

    {:ok, view, _html} = live(conn, ~p"/usage")

    window = "#usage-codex-five_hour"
    assert has_element?(view, window <> "[data-state=uncertain]", "65% used")
    assert has_element?(view, window, "may have reset since")
    assert has_element?(view, window <> "-resets-by[phx-hook=LocalTime]")
    assert has_element?(view, window <> " [role=meter][aria-valuetext*='may have reset since']")
  end

  test "says when Codex says the account may not use its allowance, and when the account changed",
       %{conn: conn} do
    record("codex", "app_server", [reading([])], account: "a")

    record("codex", "app_server", [reading(used_percent: 4.0)],
      account: "b",
      allowed: false,
      observed_at: DateTime.utc_now()
    )

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-codex-not-allowed")
    assert has_element?(view, "#usage-codex-account-changed")
    assert has_element?(view, "#usage-codex-seven_day", "4% used")
  end

  test "says which source could not be read, and since when", %{conn: conn} do
    Usage.record_failure("codex", "app_server", :timeout)

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-codex-error-app_server", "Codex's app server could not")
    assert has_element?(view, "#usage-codex-error-app_server", "timeout")
  end

  # Review 2: a refresh that lost every source looked successful, and the
  # test of the failure called the callback by hand.
  test "a refresh that cannot read a source says so", %{conn: conn} do
    harnesses = Application.get_env(:joseph, :harnesses)
    codex = Application.get_env(:joseph, Joseph.Harness.Codex)
    home = Path.join(System.tmp_dir!(), "joseph-usage-live-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :harnesses, %{"codex" => Joseph.Harness.Codex})

    Application.put_env(
      :joseph,
      Joseph.Harness.Codex,
      Keyword.merge(codex || [], command: "/nowhere/codex", home: home)
    )

    on_exit(fn ->
      Application.put_env(:joseph, :harnesses, harnesses)

      if codex,
        do: Application.put_env(:joseph, Joseph.Harness.Codex, codex),
        else: Application.delete_env(:joseph, Joseph.Harness.Codex)
    end)

    {:ok, view, _html} = live(conn, ~p"/usage")

    ExUnit.CaptureLog.capture_log(fn ->
      view |> element("#usage-refresh") |> render_click()
      render_async(view)
    end)

    assert render(view) =~ "Could not read Codex&#39;s app server"
    assert has_element?(view, "#usage-codex-error-app_server")
    refute has_element?(view, "#usage-refresh[disabled]")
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

    record(
      "codex",
      "app_server",
      [reading(key: "five_hour", label: "5-hour", used_percent: 12.0)],
      plan: "plus"
    )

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
    usage = Application.get_env(:joseph, :usage)
    Application.put_env(:joseph, :usage, Keyword.put(usage, :enabled, false))
    on_exit(fn -> Application.put_env(:joseph, :usage, usage) end)

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert has_element?(view, "#usage-off")
    assert has_element?(view, "#usage-refresh[disabled]")
  end
end
