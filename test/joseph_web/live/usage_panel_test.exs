defmodule JosephWeb.UsagePanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Usage

  defp record(harness, source, windows, extra \\ %{}) do
    Usage.record(
      Map.merge(
        %{harness: harness, source: source, observed_at: DateTime.utc_now(), windows: windows},
        extra
      )
    )
  end

  defp window(name, label, percent, resets_in, minutes \\ 10_080) do
    %{
      window: name,
      label: label,
      model: nil,
      minutes: minutes,
      percent: percent,
      resets_at: DateTime.utc_now() |> DateTime.add(resets_in) |> DateTime.truncate(:second)
    }
  end

  # What the panel's portal holds. LiveViewTest cannot look inside a
  # portal with element/2, and LazyHTML keeps a <template>'s content out
  # of its queries, so the portal is rendered and unwrapped.
  defp panel(view) do
    view
    |> element("#usage-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found?(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector),
    do: view |> panel() |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  # A reading reaches the component through PubSub and send_update, so
  # the page may draw once more before it shows.
  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("the panel never showed it")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp open(view) do
    view |> element("#nav-usage") |> render_click()
    view
  end

  test "the header's button toggles the panel on every page", %{conn: conn} do
    for path <- [~p"/", ~p"/memory", ~p"/settings", ~p"/schedules"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, ~s(#nav-usage[aria-expanded="false"][aria-haspopup="dialog"]))
      refute found?(view, "#usage-panel")

      open(view)

      assert has_element?(view, ~s(#nav-usage[aria-expanded="true"][aria-controls="usage-panel"]))
      assert found?(view, ~s(#usage-panel[role="dialog"][aria-labelledby="usage-title"]))
      assert found?(view, "#usage-empty")

      view |> element("#nav-usage") |> render_click()

      assert has_element?(view, ~s(#nav-usage[aria-expanded="false"]))
      refute found?(view, "#usage-panel")
    end
  end

  test "Esc closes the panel, and is listened for only while it is open", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#usage-menu[phx-window-keydown]")

    open(view)
    assert has_element?(view, ~s(#usage-menu[phx-key="Escape"]))

    view |> element("#usage-menu") |> render_keydown(%{"key" => "Escape"})

    refute found?(view, "#usage-panel")
    assert has_element?(view, ~s(#nav-usage[aria-expanded="false"]))
  end

  test "a click outside or on its close button closes it, and focus is handed over",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    open(view)

    # The browser sends the click outside (phx-click-away) and the close
    # button's click as the same event.
    assert found?(view, "#usage-panel[phx-click-away]")
    assert found?(view, ~s(#usage-close[aria-label="Close usage"][phx-click]))

    # The UsagePanel hook moves the focus to the title on opening and
    # back to the button on closing (assets/js/usage_panel.js).
    assert found?(view, ~s(#usage-panel[phx-hook="UsagePanel"][data-anchor="nav-usage"]))
    assert found?(view, ~s(#usage-title[tabindex="-1"]))

    view |> with_target("#usage-menu") |> render_click("close", %{})
    refute found?(view, "#usage-panel")
  end

  test "/usage opens the panel over the dashboard", %{conn: conn} do
    conn = get(conn, ~p"/usage")
    assert redirected_to(conn) == ~p"/?usage=1"

    {:ok, view, _html} = live(recycle(conn), ~p"/?usage=1")
    assert has_element?(view, ~s(#nav-usage[aria-expanded="true"]))
    assert found?(view, "#usage-panel")
  end

  test "a row for each window and model, with a meter, its reset and its age", %{conn: conn} do
    record("claude-code", "status_line", [
      window("five_hour", "5-hour", 22.4, 2 * 3600 + 600, 300),
      window("seven_day", "Weekly", 67.8, 3 * 86_400)
    ])

    record(
      "claude-code",
      "usage_api",
      [window("model:fable:10080", "Fable weekly", 130, 86_400)],
      %{account: "a", plan: "Max 20x"}
    )

    {:ok, view, _html} = live(conn, ~p"/")
    open(view)

    assert text(view, "#usage-claude-code-plan") =~ "Max 20x"
    assert text(view, "#usage-claude-code-state") == "Used up"

    meter = "#usage-claude-code-five_hour-meter"

    assert found?(
             view,
             ~s(#{meter}[role="meter"][aria-valuenow="22"][aria-valuemin="0"][aria-valuemax="100"])
           )

    assert found?(view, ~s(#{meter}[aria-labelledby="usage-claude-code-five_hour-label"]))
    assert text(view, "#usage-claude-code-five_hour-percent") == "22%"
    assert text(view, "#usage-claude-code-five_hour-reset") =~ "resets in 2 h 09 min"
    assert text(view, "#usage-claude-code-five_hour-age") =~ "just now"

    # The pace tick is drawn for the eye; its meaning is in the value text.
    assert found?(view, ~s(#{meter} > div[aria-hidden="true"][title]))

    [value_text] =
      view |> panel() |> LazyHTML.query(meter) |> LazyHTML.attribute("aria-valuetext")

    assert value_text =~ ~r/^22% used, resets in 2 h 09 min, an even pace would be at \d+%$/

    # A figure over 100 is shown as it is, and the meter's value is kept in range.
    assert found?(view, ~s(#usage-claude-code-model-fable-10080-meter[aria-valuenow="100"]))
    assert text(view, "#usage-claude-code-model-fable-10080-percent") == "130%"

    assert text(view, "#usage-claude-code-seven_day-reset") =~ "resets in 2 d 23 h"
  end

  test "a reset window has no meter value, and warnings show on the harness", %{conn: conn} do
    record("codex", "app_server", [window("five_hour", "5-hour", 80, -60, 300)], %{
      account: "c",
      plan: "Plus",
      allowed: false
    })

    Usage.record_error("claude-code", "usage_api", :token_expired)

    {:ok, view, _html} = live(conn, ~p"/")
    open(view)

    meter = "#usage-codex-five_hour-meter"
    assert found?(view, meter)
    refute found?(view, "#{meter}[role]")
    refute found?(view, "#{meter}[aria-labelledby]")
    refute found?(view, "#{meter}[aria-valuenow]")
    assert text(view, "#usage-codex-five_hour-reset") =~ "reset 1 min ago"
    assert text(view, "#usage-codex-state") == "Not allowed"
    assert found?(view, ~s(#usage-codex li[data-kind="not_allowed"]))
    assert text(view, "#usage-claude-code-state") == "Paused"
  end

  test "while open it follows new readings; while closed it reads nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/memory")
    open(view)
    assert found?(view, "#usage-empty")

    record("codex", "app_server", [window("five_hour", "5-hour", 5, 3600, 300)], %{
      account: "c",
      plan: "Plus",
      allowed: true
    })

    eventually(fn -> found?(view, ~s(#usage-codex-five_hour-meter[aria-valuenow="5"])) end)
    # No Codex session has been active, so the figure is not being read
    # again, and the panel says so.
    assert text(view, "#usage-codex-state") == "Idle"
    assert text(view, "#usage-codex-five_hour-age") =~ "no recent activity"

    Joseph.SessionHelpers.running_session(%{harness: "codex"})
    view |> element("#nav-usage") |> render_click()
    open(view)
    assert text(view, "#usage-codex-state") == "Active"
    refute text(view, "#usage-codex-five_hour-age") =~ "no recent activity"

    view |> element("#nav-usage") |> render_click()

    record("codex", "app_server", [window("five_hour", "5-hour", 9, 3600, 300)], %{
      account: "c",
      plan: "Plus"
    })

    # Drawn twice over, so the message has come and gone.
    render(view)
    refute view |> element("#usage-portal") |> render() =~ "usage-codex"

    open(view)
    assert found?(view, ~s(#usage-codex-five_hour-meter[aria-valuenow="9"]))
  end

  test "no sign-in and no jq are notes on Claude Code", %{conn: conn} do
    config = Application.get_env(:joseph, :usage)
    Application.put_env(:joseph, :usage, Keyword.put(config, :jq, nil))
    on_exit(fn -> Application.put_env(:joseph, :usage, config) end)

    Usage.record_error("claude-code", "usage_api", :not_signed_in)

    {:ok, view, _html} = live(conn, ~p"/")
    open(view)

    assert found?(view, ~s(#usage-claude-code li[data-kind="no_jq"]))

    assert text(view, ~s(#usage-claude-code li[data-kind="not_signed_in"])) =~
             "Not signed in with Claude"

    # Not an expired sign-in: the chip asks for a check because of jq alone.
    assert text(view, "#usage-claude-code-state") == "Check"
    refute view |> element("#usage-portal") |> render() =~ "Sign-in expired"
  end
end
