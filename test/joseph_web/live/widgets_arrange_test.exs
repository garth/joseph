defmodule JosephWeb.WidgetsArrangeTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Widgets

  setup do
    stop_sessions_on_exit()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgetsarrange-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    for {id, i} <- Enum.with_index(~w(alpha beta gamma)) do
      title = String.capitalize(id)

      {:ok, _} =
        Widgets.create(
          id,
          %{"title" => title, "body" => %{"type" => "markdown", "text" => title}},
          now: DateTime.add(~U[2026-12-13 09:00:00Z], i * 60),
          notes: "Fed by the schedule #{id}-refresh."
        )
    end

    :ok
  end

  defp panel(view) do
    view
    |> element("#widgets-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found?(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector),
    do: view |> panel() |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp attr(view, selector, name),
    do: view |> panel() |> LazyHTML.query(selector) |> LazyHTML.attribute(name) |> List.first()

  defp cards(view) do
    view
    |> panel()
    |> LazyHTML.query("#widgets-grid > article")
    |> LazyHTML.attribute("data-widget")
  end

  defp act(view, event, params \\ %{}),
    do: view |> with_target("#widgets-menu") |> render_click(event, params)

  defp open_arranging(conn) do
    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)
    act(view, "arrange")
    view
  end

  test "the Arrange button is a toggle that shows the tools on every card", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)

    assert found?(view, ~s(#widgets-head #widgets-arrange[aria-pressed="false"]))
    refute found?(view, "#widget-alpha-tools")
    # Ask Joseph is on every card in both modes.
    assert found?(view, ~s(#widget-alpha-ask[aria-label="Ask Joseph about Alpha"]))

    act(view, "arrange")
    assert found?(view, ~s(#widgets-arrange[aria-pressed="true"]))
    assert text(view, "#widgets-arrange") == "Done"
    assert found?(view, "#widgets-arrange-help")
    assert text(view, "#widgets-status") =~ "Arrange mode"
    assert found?(view, ~s(#widgets-grid[phx-hook="WidgetsArrange"][data-target="#widgets-menu"]))

    for id <- ~w(alpha beta gamma) do
      assert found?(view, ~s(#widget-#{id}[tabindex="-1"]))
      assert found?(view, ~s(#widget-#{id}-tools[role="group"]))
      assert found?(view, ~s(#widget-#{id}-up[aria-label]))
      assert found?(view, ~s(#widget-#{id}-down[aria-label]))
      assert found?(view, ~s(#widget-#{id}-width[aria-pressed="false"]))
      assert found?(view, ~s(#widget-#{id}-hide[aria-label]))
      assert found?(view, ~s(#widget-#{id}-delete[aria-label]))
      assert found?(view, ~s(#widget-#{id} [data-drag-handle][draggable="true"]))
    end

    # The ends stay focusable, marked aria-disabled.
    assert attr(view, "#widget-alpha-up", "aria-disabled") == "true"
    assert attr(view, "#widget-gamma-down", "aria-disabled") == "true"
    assert attr(view, "#widget-beta-up", "aria-disabled") == nil

    act(view, "done")
    refute found?(view, "#widget-alpha-tools")
    assert text(view, "#widgets-status") =~ "Done arranging"
  end

  test "moving up and down reorders, announces and keeps the focus", %{conn: conn} do
    view = open_arranging(conn)
    assert cards(view) == ~w(alpha beta gamma)

    act(view, "move", %{"id" => "gamma", "dir" => "up"})
    assert cards(view) == ~w(alpha gamma beta)
    assert text(view, "#widgets-status") == "Gamma moved up, now 2 of 3."
    assert_push_event(view, "widgets:focus", %{to: "#widget-gamma-up"})

    act(view, "move", %{"id" => "alpha", "dir" => "up"})
    assert cards(view) == ~w(alpha gamma beta)
    assert text(view, "#widgets-status") == "Alpha is already first."

    act(view, "move", %{"id" => "alpha", "dir" => "down"})
    assert cards(view) == ~w(gamma alpha beta)

    # The drag hook gives the place among the shown widgets.
    act(view, "move_to", %{"id" => "beta", "index" => 0})
    assert cards(view) == ~w(beta gamma alpha)
    assert text(view, "#widgets-status") == "Beta moved, now 1 of 3."

    # The order is kept for every page.
    assert Enum.map(Widgets.list(), & &1.id) == ~w(beta gamma alpha)
    {:ok, other, _html} = live(conn, ~p"/schedules?widgets=1")
    render(other)
    assert cards(other) == ~w(beta gamma alpha)
  end

  test "width is a toggle saved for wide screens", %{conn: conn} do
    view = open_arranging(conn)
    assert attr(view, "#widget-beta", "data-size") == "half"

    act(view, "width", %{"id" => "beta", "width" => "full"})
    assert attr(view, "#widget-beta", "data-size") == "full"
    assert attr(view, "#widget-beta-width", "aria-pressed") == "true"
    assert text(view, "#widgets-status") =~ "Beta is now wide"
    assert_push_event(view, "widgets:focus", %{to: "#widget-beta-width"})
  end

  test "hide and show, with a folded Hidden list and a note outside Arrange mode", %{conn: conn} do
    view = open_arranging(conn)
    act(view, "hide", %{"id" => "beta"})

    assert cards(view) == ~w(alpha gamma)
    assert text(view, "#widgets-status") =~ "Beta hidden"
    assert_push_event(view, "widgets:focus", %{to: "#widgets-hidden-toggle"})

    assert found?(view, ~s(#widgets-hidden-toggle[aria-expanded="false"]))
    assert found?(view, "#widgets-hidden-list[hidden]")
    act(view, "section", %{"section" => "hidden"})
    assert found?(view, ~s(#widgets-hidden-toggle[aria-expanded="true"]))
    refute found?(view, "#widgets-hidden-list[hidden]")
    assert found?(view, ~s(#widget-beta-show[aria-label="Show Beta"]))

    act(view, "done")
    refute found?(view, "#widgets-hidden")
    assert text(view, "#widgets-hidden-note") =~ "1 widget is hidden"

    act(view, "arrange")
    act(view, "show", %{"id" => "beta"})
    assert cards(view) == ~w(alpha beta gamma)
    assert text(view, "#widgets-status") == "Beta shown, at 2 of 3."
    assert_push_event(view, "widgets:focus", %{to: "#widget-beta"})
    refute found?(view, "#widgets-hidden")
  end

  test "delete asks first, tells Joseph, and Restore brings it back", %{conn: conn} do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    view = open_arranging(conn)

    act(view, "delete", %{"id" => "beta"})
    assert found?(view, ~s(#widget-beta-confirm[role="group"]))
    assert text(view, "#widget-beta-confirm-text") =~ "Delete Beta?"
    assert_push_event(view, "widgets:focus", %{to: "#widget-beta-keep"})
    assert cards(view) == ~w(alpha beta gamma)

    act(view, "keep", %{"id" => "beta"})
    refute found?(view, "#widget-beta-confirm")
    assert_push_event(view, "widgets:focus", %{to: "#widget-beta-delete"})
    assert Sessions.list_inputs(joseph.id) == []

    act(view, "delete", %{"id" => "beta"})
    act(view, "confirm_delete", %{"id" => "beta"})
    assert cards(view) == ~w(alpha gamma)
    assert text(view, "#widgets-status") =~ "Beta deleted, and Joseph has been told"
    assert_push_event(view, "widgets:focus", %{to: "#widgets-deleted-toggle"})

    assert [input] = Sessions.list_inputs(joseph.id)

    assert %{"type" => "widget_deleted", "widget" => %{"id" => "beta"}} =
             Jason.decode!(input.body)

    act(view, "section", %{"section" => "deleted"})
    assert text(view, "#widgets-deleted-beta") =~ "Beta"
    assert found?(view, ~s(#widget-beta-restore[aria-label="Restore Beta"]))

    act(view, "restore", %{"id" => "beta"})
    assert cards(view) == ~w(alpha beta gamma)
    assert text(view, "#widgets-status") == "Beta restored."
    refute found?(view, "#widgets-deleted")
    assert length(Sessions.list_inputs(joseph.id)) == 1

    assert ["delete", "restore"] =
             for(
               e <- Sessions.list_events(joseph.id),
               e.type == "widget_changed",
               do: e.payload["op"]
             )
  end

  test "only the widget awaiting confirmation can be deleted", %{conn: conn} do
    view = open_arranging(conn)

    # Straight to the confirmation, and for another widget than the one
    # asked about: nothing goes.
    act(view, "confirm_delete", %{"id" => "beta"})
    assert cards(view) == ~w(alpha beta gamma)

    act(view, "delete", %{"id" => "beta"})
    act(view, "confirm_delete", %{"id" => "gamma"})
    assert cards(view) == ~w(alpha beta gamma)
    assert text(view, "#widgets-status") =~ "Choose Delete on Gamma first"
    assert {:ok, _} = Widgets.get("gamma")
  end

  test "a device logged out since the page opened changes nothing", %{conn: conn, device: device} do
    view = open_arranging(conn)
    act(view, "delete", %{"id" => "beta"})

    # Revoked in the database, before its page has been closed.
    device
    |> Ecto.Changeset.change(revoked_at: DateTime.utc_now())
    |> Joseph.Repo.update!()

    act(view, "confirm_delete", %{"id" => "beta"})
    act(view, "move", %{"id" => "gamma", "dir" => "up"})
    act(view, "hide", %{"id" => "alpha"})

    assert text(view, "#widgets-status") =~ "logged out"
    assert {:ok, _} = Widgets.get("beta")

    assert Enum.map(Widgets.list(), &{&1.id, &1.hidden}) == [
             {"alpha", false},
             {"beta", false},
             {"gamma", false}
           ]
  end

  test "hiding tells Joseph nothing", %{conn: conn} do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    view = open_arranging(conn)
    act(view, "hide", %{"id" => "alpha"})
    assert Sessions.list_inputs(joseph.id) == []
  end

  test "Ask Joseph closes the overlay and asks the page to fill the box, sending nothing", %{
    conn: conn
  } do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)

    act(view, "ask", %{"id" => "gamma"})
    refute found?(view, "#widgets-panel")
    assert_push_event(view, "widgets:ask", %{text: "About the widget `gamma` (Gamma): "})
    assert Sessions.list_inputs(joseph.id) == []
  end

  test "a change on another page shows at once", %{conn: conn} do
    view = open_arranging(conn)
    {:ok, _} = Widgets.arrange([{:order, ~w(gamma)}], by: "Joseph")

    Enum.reduce_while(1..50, nil, fn _, _ ->
      if cards(view) == ~w(gamma alpha beta),
        do: {:halt, :ok},
        else: Process.sleep(10) && {:cont, nil}
    end)

    assert cards(view) == ~w(gamma alpha beta)
  end

  test "with every widget hidden the overlay says so", %{conn: conn} do
    {:ok, _} =
      Widgets.arrange(for(id <- ~w(alpha beta gamma), do: {:set, id, %{hidden: true}}),
        by: "user"
      )

    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)
    assert found?(view, "#widgets-all-hidden")
    refute found?(view, "#widgets-grid")
    assert found?(view, "#widgets-arrange")
  end
end
