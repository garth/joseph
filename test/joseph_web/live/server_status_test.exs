defmodule JosephWeb.ServerStatusTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.ServerStatus
  alias JosephWeb.ServerStatusComponent

  @gb 1024 * 1024 * 1024

  defp sample(cpu, memory) do
    %ServerStatus{
      cpu: cpu,
      memory: memory,
      memory_used: 37 * @gb,
      memory_total: 60 * @gb,
      at: DateTime.utc_now()
    }
  end

  test "the header shows a dash for each figure before there is a sample", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#nav-server-status[href='/dashboard/live/os_mon']")
    assert has_element?(view, "#server-cpu-value", "—")
    assert has_element?(view, "#server-mem-value", "—")

    assert has_element?(
             view,
             "#nav-server-status[aria-label='Server status: CPU not known, Mem not known']"
           )
  end

  test "the header follows each sample, on every page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/schedules")

    ServerStatus.broadcast(sample(23.4, 61.2))

    # The page hands the sample on with send_update/2, a message of its
    # own, so the first render may be from before it.
    render(view)
    assert has_element?(view, "#server-cpu-value", "23%")
    assert has_element?(view, "#server-mem-value", "61%")
    assert has_element?(view, "#server-cpu [data-level='normal']")

    assert has_element?(
             view,
             "#nav-server-status[aria-label='Server status: CPU 23%, Mem 61%']"
           )

    ServerStatus.broadcast(sample(97.0, 85.0))
    render(view)
    assert has_element?(view, "#server-cpu [data-level='full']")
    assert has_element?(view, "#server-mem [data-level='high']")
  end

  test "it shows at every width, a phone's too" do
    html = render_component(ServerStatusComponent, id: "server-status")

    [class] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#nav-server-status")
      |> LazyHTML.attribute("class")

    # No hidden at any width, whatever its variant (hidden, max-sm:hidden).
    refute class =~ ~r/(^|\s)([\w\[\]\-.]+:)*hidden(\s|$)/
  end

  test "labels/1 names the figures and gives the memory in gigabytes" do
    labels = ServerStatusComponent.labels(sample(23.4, 61.2))
    assert labels.aria == "Server status: CPU 23%, Mem 61%"
    assert labels.title == "Server status\nCPU 23%\nMemory 61% (37.0 GB of 60.0 GB)"
  end
end
