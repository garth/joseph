defmodule JosephWeb.WidgetsPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Widgets

  @fitness %{
    "title" => "Calories today",
    "description" => "Eaten today against the daily aim",
    "icon" => "hero-fire",
    "stale_after" => "2h",
    "data" => %{
      "values" => %{
        "eaten" => "number",
        "aim" => "number",
        "state" => "string",
        "off_by" => "number",
        "notes" => "markdown",
        "since" => "instant"
      }
    },
    "body" => %{
      "type" => "stack",
      "children" => [
        %{
          "type" => "progress",
          "label" => "Eaten",
          "value" => %{"$value" => "eaten"},
          "max" => %{"$value" => "aim"},
          "format" => "integer",
          "unit" => "kcal",
          "show" => "remaining",
          "over" => "bad"
        },
        %{
          "type" => "row",
          "children" => [
            %{
              "type" => "status",
              "label" => "Target",
              "value" => %{"$value" => "state"},
              "tones" => %{"on target" => "ok", "off target" => "bad"}
            },
            %{
              "type" => "stat",
              "label" => "Weight",
              "value" => 82.4,
              "unit" => "kg",
              "decimals" => 1,
              "delta" => %{"$value" => "off_by"},
              "good" => "down"
            }
          ]
        },
        %{"type" => "markdown", "text" => %{"$value" => "notes"}},
        %{"type" => "timestamp", "label" => "Since", "value" => %{"$value" => "since"}}
      ]
    }
  }

  setup do
    root =
      Path.join(System.tmp_dir!(), "joseph-widgetspanel-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    :ok
  end

  # What the overlay's portal holds: LiveViewTest cannot look inside a
  # portal with element/2, so it is rendered and unwrapped.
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

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("it never showed")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp toggle(view) do
    view |> element("#widgets-toggle") |> render_click()
    view
  end

  test "the header's button opens and closes the overlay on every page", %{conn: conn} do
    for path <- [~p"/", ~p"/memory", ~p"/schedules"] do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               ~s(#widgets-toggle[aria-expanded="false"][aria-haspopup="dialog"])
             )

      refute found?(view, "#widgets-panel")

      toggle(view)

      assert has_element?(
               view,
               ~s(#widgets-toggle[aria-expanded="true"][aria-controls="widgets-panel"])
             )

      assert found?(view, ~s(#widgets-panel[role="dialog"][aria-labelledby="widgets-title"]))
      assert found?(view, "#widgets-empty")

      toggle(view)
      refute found?(view, "#widgets-panel")
    end
  end

  test "the header sits outside the scrolling body, so it stays fixed", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)

    # The panel does not scroll; its header holds the title and Close, and
    # the cards (or the empty note) live in the body that scrolls.
    assert found?(view, "#widgets-panel > #widgets-head #widgets-title")

    assert found?(
             view,
             ~s(#widgets-panel > #widgets-head #widgets-close[aria-label="Close widgets"])
           )

    assert found?(view, "#widgets-panel > #widgets-body #widgets-empty")
    refute found?(view, "#widgets-body #widgets-title")
    refute found?(view, "#widgets-body #widgets-close")
  end

  test "the button asks for the opposite of what is shown, never a toggle", %{conn: conn} do
    # A tap on it while the overlay is open is also a click away from the
    # panel, which closes it first; a toggle sent after that reopened it.
    {:ok, view, _html} = live(conn, ~p"/")
    assert render(element(view, "#widgets-toggle")) =~ "&quot;event&quot;:&quot;open&quot;"
    toggle(view)
    html = render(element(view, "#widgets-toggle"))
    assert html =~ "&quot;event&quot;:&quot;close&quot;"
    view |> with_target("#widgets-menu") |> render_click("close", %{})
    view |> with_target("#widgets-menu") |> render_click("close", %{})
    refute found?(view, "#widgets-panel")
  end

  test "Esc and the close button close it, and widgets=1 opens it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?widgets=1")
    render(view)
    assert found?(view, "#widgets-panel")

    assert has_element?(view, ~s(#widgets-menu[phx-key="Escape"]))
    view |> element("#widgets-menu") |> render_keydown(%{"key" => "Escape"})
    refute found?(view, "#widgets-panel")
    refute has_element?(view, "#widgets-menu[phx-window-keydown]")

    toggle(view)
    assert found?(view, "#widgets-panel")
    # The close button is inside the portal, where element/2 cannot reach.
    assert found?(view, ~s(#widgets-close[aria-label="Close widgets"]))
    view |> with_target("#widgets-menu") |> render_click("close", %{})
    refute found?(view, "#widgets-panel")
  end

  test "a widget is drawn from its spec and values", %{conn: conn} do
    {:ok, _} = Widgets.create("fitness", @fitness)

    {:ok, _} =
      Widgets.set_data(
        "fitness",
        %{
          "eaten" => 1840,
          "aim" => 2300,
          "state" => "on target",
          "off_by" => -0.6,
          "notes" => "- [Food log](https://example.com/log)\n- <script>alert(1)</script>",
          "since" => "2026-12-01T08:00:00Z"
        },
        by: "Joseph"
      )

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert found?(view, ~s(#widget-fitness[aria-labelledby="widget-fitness-title"]))
    assert text(view, "#widget-fitness-title") == "Calories today"
    assert text(view, "#widget-fitness-body-0-figure") == "460 kcal left"

    assert found?(
             view,
             ~s(#widget-fitness-body-0 [role="meter"][aria-valuenow="1840"][aria-valuemax="2300"][aria-valuetext="460 kcal left"])
           )

    assert found?(view, ~s(#widget-fitness-body-1-0-chip[data-tone="success"]))
    assert text(view, "#widget-fitness-body-1-0-chip") =~ "Good:"
    assert text(view, "#widget-fitness-body-1-0-chip") =~ "on target"
    assert text(view, "#widget-fitness-body-1-1") =~ "82.4 kg"
    assert text(view, "#widget-fitness-body-1-1-delta") =~ "down 0.6 kg"
    assert found?(view, ~s(#widget-fitness-body-1-1-delta[data-tone="ok"]))

    # Markdown keeps a safe link, and HTML is shown as text.
    assert found?(view, ~s(#widget-fitness-body-2 a[href="https://example.com/log"]))
    refute found?(view, "#widget-fitness-body-2 script")
    assert text(view, "#widget-fitness-body-2") =~ "<script>alert(1)</script>"

    assert found?(
             view,
             ~s(#widget-fitness-body-3-time[phx-hook="WidgetTime"][datetime="2026-12-01T08:00:00Z"])
           )

    footer = text(view, "#widget-fitness-footer")
    assert footer =~ "ago"
    refute footer =~ "Joseph"
    refute text(view, "#widgets-head") =~ "Kept up to date"
  end

  test "text an agent wrote is escaped everywhere", %{conn: conn} do
    spec = %{
      "title" => "<img src=x onerror=alert(1)>",
      "body" => %{"type" => "stat", "label" => "<b>bold</b>", "value" => "<i>x</i>"}
    }

    {:ok, _} = Widgets.create("escape", spec)
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    refute found?(view, "#widget-escape img")
    refute found?(view, "#widget-escape b")
    refute found?(view, "#widget-escape i")
    assert text(view, "#widget-escape-title") == "<img src=x onerror=alert(1)>"
  end

  test "a stale widget says so, and a broken one lists its problems", %{conn: conn} do
    {:ok, _} = Widgets.create("fitness", @fitness)
    old = DateTime.add(DateTime.utc_now(), -3, :hour)
    {:ok, _} = Widgets.set_data("fitness", %{"eaten" => 10}, now: old)

    {:ok, _} =
      Widgets.create("broken", %{
        "title" => "Broken",
        "body" => %{"type" => "markdown", "text" => "x"}
      })

    path = Path.join(Widgets.dir(), "broken/widget.md")
    File.write!(path, String.replace(File.read!(path), "\"markdown\"", "\"iframe\""))

    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    assert found?(view, ~s(#widget-fitness[data-stale="true"]))
    assert text(view, "#widget-fitness-stale") =~ "expected every 2 h 00 min; last update 3 h"
    assert text(view, "#widget-broken-problems") =~ "/body/type"
  end

  test "a widget made while the overlay is open shows at once", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)
    assert found?(view, "#widgets-empty")

    {:ok, _} = Widgets.create("fitness", @fitness)
    eventually(fn -> found?(view, "#widget-fitness") end)
    assert found?(view, "#widget-fitness-fresh")
  end

  test "two widgets never give the same DOM id, whatever their ids", %{conn: conn} do
    # fitness's title would be widget-fitness-title, the card of fitness-title.
    {:ok, _} = Widgets.create("fitness", @fitness)
    {:ok, _} = Widgets.create("fitness-title", %{@fitness | "title" => "Other"})
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    ids = view |> panel() |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")
    assert ids -- Enum.uniq(ids) == []

    assert found?(view, ~s(#widget-fitness_title[data-widget="fitness-title"]))
    assert text(view, "#widget-fitness_title-title") == "Other"
    assert text(view, "#widget-fitness-title") == "Calories today"
  end

  test "a change to one widget reads that widget alone", %{conn: conn} do
    {:ok, _} = Widgets.create("fitness", @fitness)
    {:ok, _} = Widgets.create("other", %{@fitness | "title" => "Other"})
    {:ok, view, _html} = live(conn, ~p"/")
    toggle(view)

    # A change to another widget's files that no one has told the page of.
    path = Path.join(Widgets.dir(), "other/widget.md")
    File.write!(path, String.replace(File.read!(path), "\"progress\"", "\"iframe\""))

    {:ok, _} = Widgets.set_data("fitness", %{"eaten" => 2000, "aim" => 2300})
    eventually(fn -> text(view, "#widget-fitness-body-0-figure") == "300 kcal left" end)
    refute found?(view, "#widget-other-problems")

    # The next look reads them all.
    toggle(view)
    toggle(view)
    assert found?(view, "#widget-other-problems")
  end

  describe "the mark for changes not seen" do
    test "closing marks as seen only what the overlay drew", %{conn: conn} do
      made = DateTime.add(DateTime.utc_now(), -60)
      {:ok, _} = Widgets.create("fitness", @fitness, now: made)
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      refute Widgets.unseen?(Widgets.marks())

      # The look, then a change whose word has not reached this page when
      # it closes, both before now.
      put = fn key, at ->
        Joseph.Repo.insert!(
          %Joseph.Preferences.Preference{key: key, value: DateTime.to_iso8601(at)},
          on_conflict: {:replace, [:value, :updated_at]},
          conflict_target: :key
        )
      end

      put.("widgets.seen_at", DateTime.add(made, 10))
      put.("widgets.changed_at", DateTime.add(made, 20))

      toggle(view)
      assert Widgets.unseen?(Widgets.marks())
    end

    test "a change puts a dot on the button, and opening clears it on every page", %{conn: conn} do
      {:ok, phone, _html} = live(conn, ~p"/")
      {:ok, desktop, _html} = live(conn, ~p"/schedules")
      refute has_element?(phone, "#widgets-dot")
      assert has_element?(phone, ~s(#widgets-toggle[aria-label="Widgets"]))

      {:ok, _} = Widgets.create("fitness", @fitness)

      for view <- [phone, desktop] do
        eventually(fn -> has_element?(view, "#widgets-dot") end)

        assert has_element?(
                 view,
                 ~s(#widgets-toggle[aria-label="Widgets, with changes you have not seen"])
               )

        assert view |> element("#widgets-news") |> render() =~ "changes you have not seen"
      end

      toggle(phone)
      assert found?(phone, "#widget-fitness-fresh")
      refute has_element?(phone, "#widgets-dot")
      eventually(fn -> not has_element?(desktop, "#widgets-dot") end)
      refute desktop |> element("#widgets-news") |> render() =~ "changes"

      # Seen once, the card is no longer marked the next time.
      toggle(phone)
      toggle(phone)
      refute found?(phone, "#widget-fitness-fresh")
    end

    test "a page loaded after a change shows the dot", %{conn: conn} do
      {:ok, _} = Widgets.create("fitness", @fitness)
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#widgets-dot")

      Widgets.mark_seen(DateTime.add(DateTime.utc_now(), 1))
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#widgets-dot")
    end
  end
end
