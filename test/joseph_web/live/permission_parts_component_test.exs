defmodule JosephWeb.PermissionPartsComponentTest do
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  defp log(conn, lines) do
    request = %{
      "tool_name" => "Bash",
      "tool_input" => %{"command" => Enum.map_join(1..lines, "\n", &"echo #{&1}")}
    }

    {:ok, view, _html} =
      live_isolated(conn, JosephWeb.PermissionRecordLive, session: %{"request" => request})

    view
  end

  defp echoes(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".exact-line")
    |> Enum.map(&LazyHTML.text/1)
  end

  test "the log draws a request of a few hundred lines at once", %{conn: conn} do
    view = log(conn, 400)
    assert length(echoes(view)) == 400
    refute has_element?(view, "button")
  end

  test "the log draws a longer one when asked, and every line of it can be reached",
       %{conn: conn} do
    view = log(conn, 1200)
    assert echoes(view) == []
    assert has_element?(view, "#log-show", "1,200 lines")

    view |> element("#log-show") |> render_click()
    first = echoes(view)
    assert hd(first) == "echo 1"
    assert has_element?(view, "#log-pager-top", "Part 1 of 3")
    assert has_element?(view, "#log-pager-top button[title='Previous part'][disabled]")

    [second, third] =
      for _ <- 2..3 do
        view |> element("#log-pager-end button[title='Next part']") |> render_click()
        echoes(view)
      end

    assert first ++ second ++ third == Enum.map(1..1200, &"echo #{&1}")
    # The numbers beside the lines go on from the part before.
    assert has_element?(view, "pre[style*='--exact-first: #{length(first ++ second)}']")
    assert has_element?(view, "#log-pager-end button[title='Next part'][disabled]")
  end
end
