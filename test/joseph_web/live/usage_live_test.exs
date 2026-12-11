defmodule JosephWeb.UsageLiveTest do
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

  test "the header links to the page, which says when nothing has been read", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s(#nav-usage[href="/usage"]))

    {:ok, view, _html} = live(conn, ~p"/usage")
    assert has_element?(view, "#usage-empty")
  end

  test "a row for each window and model, with a meter, its reset and its age", %{conn: conn} do
    record("claude-code", "status_line", [
      window("five_hour", "5-hour", 22.4, 2 * 3600 + 600, 300),
      window("seven_day", "Weekly", 67.8, 3 * 86_400)
    ])

    record("claude-code", "usage_api", [window("model:fable", "Fable", 100, 86_400)], %{
      account: "a",
      plan: "Max 20x"
    })

    {:ok, view, _html} = live(conn, ~p"/usage")

    assert view |> element("#usage-claude-code h2 + span") |> render() =~ "Max 20x"
    assert view |> element("#usage-claude-code-state") |> render() =~ "Used up"

    meter = ~s(#usage-claude-code-five_hour-meter[role="meter"][aria-valuenow="22"])
    assert has_element?(view, meter)

    assert has_element?(
             view,
             ~s(#usage-claude-code-five_hour-meter[aria-valuemin="0"][aria-valuemax="100"])
           )

    assert view |> element("#usage-claude-code-five_hour-percent") |> render() =~ "22%"

    assert view |> element("#usage-claude-code-five_hour-reset") |> render() =~
             "resets in 2 h 09 min"

    assert view |> element("#usage-claude-code-five_hour-age") |> render() =~ "just now"
    assert has_element?(view, "#usage-claude-code-model-fable-meter[aria-valuenow=\"100\"]")

    assert view |> element("#usage-claude-code-seven_day-reset") |> render() =~
             "resets in 2 d 23 h"
  end

  test "a reset window shows no meter value, and warnings show on the harness", %{conn: conn} do
    record("codex", "app_server", [window("five_hour", "5-hour", 80, -60, 300)], %{
      account: "c",
      plan: "Plus",
      allowed: false
    })

    Usage.record_error("claude-code", "usage_api", :token_expired)

    {:ok, view, _html} = live(conn, ~p"/usage")

    refute has_element?(view, ~s(#usage-codex-five_hour-meter[role="meter"]))
    assert view |> element("#usage-codex-five_hour-reset") |> render() =~ "reset 1 min ago"
    assert view |> element("#usage-codex-state") |> render() =~ "Not allowed"
    assert has_element?(view, ~s(#usage-codex li[data-kind="not_allowed"]))
    assert view |> element("#usage-claude-code-state") |> render() =~ "Paused"

    # A new reading comes in while the page is open.
    record("codex", "app_server", [window("five_hour", "5-hour", 5, 3600, 300)], %{
      account: "c",
      plan: "Plus",
      allowed: true
    })

    assert has_element?(view, ~s(#usage-codex-five_hour-meter[aria-valuenow="5"]))
    assert view |> element("#usage-codex-state") |> render() =~ "Active"
  end
end
