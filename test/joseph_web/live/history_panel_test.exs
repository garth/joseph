defmodule JosephWeb.HistoryPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.History.Masks
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  defp say(session, text) do
    {:ok, event} = Tasks.notify_user(Sessions.get_session(session.id), text, [], nil)
    event
  end

  defp tell(text) do
    {:ok, _input} = Coordinator.send_message(text)
    session = Sessions.coordinator()
    :ok = Sessions.signal(session.id, "turn_ended")
    session
  end

  defp reset do
    {:ok, session} = Coordinator.restart()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  defp seq(session, type) do
    session.id
    |> Sessions.list_events()
    |> Enum.filter(&(&1.type == type))
    |> List.last()
    |> Map.fetch!(:seq)
  end

  # What the overlay's portal holds: LiveViewTest cannot look inside a
  # portal with element/2, so it is rendered and unwrapped.
  defp panel(view) do
    view
    |> element("#history-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found?(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector),
    do:
      view
      |> panel()
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp toggle(view) do
    view |> element("#history-toggle") |> render_click()
    view
  end

  defp search(view, query, scope \\ nil) do
    view
    |> with_target("#history-menu")
    |> render_change("search", %{"search" => %{"q" => query, "in" => scope}})

    view
  end

  defp event(view, name, params) do
    view |> with_target("#history-menu") |> render_click(name, params)
    view
  end

  describe "the button and the overlay" do
    test "the header's button opens and closes it on every page", %{conn: conn} do
      for path <- [~p"/", ~p"/memory", ~p"/schedules", ~p"/history/1"] do
        {:ok, view, _html} = live(conn, path)

        assert has_element?(
                 view,
                 ~s(#history-toggle[aria-expanded="false"][aria-haspopup="dialog"][aria-label="History"][title="History"])
               )

        refute found?(view, "#history-panel")

        toggle(view)

        assert has_element?(
                 view,
                 ~s(#history-toggle[aria-expanded="true"][aria-controls="history-panel"])
               )

        assert found?(
                 view,
                 ~s(#history-panel[role="dialog"][aria-labelledby="history-title"][aria-describedby="history-summary"][phx-hook="OverlayPanel"][data-title="history-title"][data-anchor="history-toggle"])
               )

        assert found?(view, ~s(#history-panel > #history-head #history-title[tabindex="-1"]))
        assert found?(view, "#history-panel > #history-head #history-search")
        assert found?(view, "#history-panel > #history-body #conversation-1")

        toggle(view)
        refute found?(view, "#history-panel")
      end
    end

    test "has the workspaces overlay's shell and classes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      view |> element("#workspaces-toggle") |> render_click()

      # Both overlays are the one shell: scrim, panel, fixed header, body.
      for name <- ~w(history workspaces) do
        assert view
               |> element("##{name}-portal")
               |> render()
               |> String.replace(~r{</?template[^>]*>}, "")
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(
                 "##{name}-scrim.widgets-scrim + ##{name}-panel.widgets-panel.overlay-panel.#{name}-panel > ##{name}-head.widgets-head + ##{name}-body.widgets-body"
               )
               |> Enum.any?()
      end
    end

    test "sits where the History link was, after the memory button", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#memories-menu + #history-menu #history-toggle")
      refute has_element?(view, "#nav-history")
      assert "hidden" in classes(view, "#history-toggle")
      assert "sm:inline-flex" in classes(view, "#history-toggle")
    end

    test "Esc and the close button close it, and history=1 opens it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/?history=1")
      render(view)
      assert found?(view, "#history-panel")

      assert has_element?(view, ~s(#history-menu[phx-key="Escape"]))
      view |> element("#history-menu") |> render_keydown(%{"key" => "Escape"})
      refute found?(view, "#history-panel")
      refute has_element?(view, "#history-menu[phx-window-keydown]")

      toggle(view)
      assert found?(view, ~s(#history-close[aria-label="Close history"]))
      event(view, "close", %{})
      refute found?(view, "#history-panel")
    end

    test "the phone's menu opens the same overlay", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      html = view |> element("button#menu-history[aria-haspopup='dialog']") |> render()
      assert html =~ "&quot;event&quot;:&quot;open&quot;"
      assert html =~ "#history-menu"

      event(view, "open", %{})
      assert found?(view, "#history-panel")
    end

    test "the reader's list button opens it over the conversation", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/history/1")
      html = view |> element("button#history-back[aria-label='All conversations']") |> render()
      assert html =~ "&quot;event&quot;:&quot;open&quot;"
      assert html =~ "#history-menu"

      event(view, "open", %{})
      assert found?(view, "#history-panel #conversation-1")
      assert has_element?(view, "#history-messages")
    end
  end

  describe "the list" do
    test "lists the conversations newest first, each leading to its reader", %{
      conn: conn,
      session: first
    } do
      tell("Is the backup done?")
      say(first, "Yes.")
      reset()

      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)

      assert text(view, "#history-summary") == "2 conversations"
      assert found?(view, "#conversations > li:first-child#conversation-2")
      assert text(view, "#conversation-2-ended") == "Current"
      assert text(view, "#conversation-1") =~ "Is the backup done?"
      assert text(view, "#conversation-1-ended") == "Reset"
      assert text(view, "#conversation-1-count") == "2 messages"
      assert found?(view, "#conversation-1-start")
      assert found?(view, "#conversation-1-end")
      refute found?(view, "#conversation-2-end")
      refute found?(view, "#history-pager")

      # Choosing one goes to the reader, a live navigation.
      assert found?(
               view,
               ~s(a#conversation-1-link[href="/history/1"][data-phx-link="redirect"])
             )
    end

    test "pages a long list", %{conn: conn} do
      for _ <- 1..21, do: reset()

      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view)
      assert found?(view, "#conversation-22")
      refute found?(view, "#conversation-2")
      assert found?(view, ~s(button#history-newer[aria-disabled="true"]))
      refute found?(view, "#history-newer[phx-click]")
      assert text(view, "#history-pager") =~ "Page 1 of 2"

      event(view, "page", %{"page" => 2})
      assert found?(view, "#conversation-1")
      refute found?(view, "#conversation-22")
      assert found?(view, ~s(button#history-older[aria-disabled="true"]))
      refute found?(view, "#history-newer[aria-disabled]")

      # Closed and opened again, it starts at the first page.
      toggle(view) |> toggle()
      assert found?(view, "#conversation-22")

      # A page past the end shows the last.
      {:ok, view, _html} = live(conn, ~p"/?history=1&history_page=9")
      render(view)
      assert found?(view, "#conversation-1")
    end
  end

  describe "the search" do
    test "searches every conversation and leads to the message", %{conn: conn, session: first} do
      tell("Check the photo backup")
      second = reset()
      hit = say(second, "The photo backup ran at 04:10.")
      # It searches the masked copies, which the masker makes.
      Masks.sweep()

      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view) |> search("photo backup")

      assert text(view, "#history-summary") == "2 messages found"
      assert text(view, "#history-hits-title") == "2 messages found"
      assert text(view, "#hit-2-#{hit.seq} mark") =~ "backup"
      assert text(view, "#hit-1-#{seq(first, "input_queued")}") =~ "Conversation 1"
      refute found?(view, "#history-list")

      assert found?(
               view,
               ~s(#hit-2-#{hit.seq} a[href="/history/2?at=#{hit.seq}"][data-phx-link="redirect"])
             )

      {:ok, reader, _html} = live(conn, ~p"/history/2?at=#{hit.seq}")
      assert has_element?(reader, "#history-messages[data-target='messages-#{hit.seq}']")

      search(view, "zebra")
      assert found?(view, "#history-no-hits")

      search(view, "a b c d e f g h i")
      assert found?(view, "#history-too-many-words")
      refute found?(view, "#history-no-hits")

      # Emptied, it is the list again.
      search(view, "")
      assert found?(view, "#history-list #conversation-1")
    end

    test "a search that stopped short says so and offers each conversation", %{
      conn: conn,
      session: first
    } do
      tell("The needle is here")
      for n <- 1..10, do: say(first, "Hay #{n}")
      second = reset()
      for n <- 1..10, do: say(second, "Hay #{n}")
      Masks.sweep()

      Application.put_env(:joseph, :history_scan_events, 5)
      on_exit(fn -> Application.delete_env(:joseph, :history_scan_events) end)

      {:ok, view, _html} = live(conn, ~p"/?history=1&history_q=needle")
      render(view)
      assert text(view, "#history-no-hits") =~ "The search stopped there"
      assert found?(view, "#history-search-partial")
      assert found?(view, "button#history-search-in-2")
      assert found?(view, "button#history-search-in-1")

      Application.delete_env(:joseph, :history_scan_events)
      event(view, "scope", %{"in" => "1"})
      assert text(view, "#history-scope") =~ "conversation 1"
      assert text(view, "#history-hits-title") == "1 message found"
      refute found?(view, "#history-search-partial")
      # The search field keeps the scope.
      assert found?(view, ~s(#history-search input[type="hidden"][name="search[in]"][value="1"]))

      event(view, "scope", %{"in" => ""})
      refute found?(view, "#history-scope")
      assert text(view, "#history-hits-title") == "1 message found"

      # A conversation that is not there: every one is searched, and it says so.
      {:ok, view, _html} = live(conn, ~p"/?history=1&history_q=needle&history_in=9")
      render(view)
      assert text(view, "#history-scope-missing") =~ "no conversation 9"
      refute found?(view, "#history-scope")
    end

    test "a search that cannot place a late message says so", %{conn: conn, session: first} do
      say(first, "needle in the first")
      second = reset()
      say(second, "needle in the second")

      # An older release let the first conversation write after the reset.
      Joseph.Repo.insert!(%Sessions.Event{
        session_id: first.id,
        seq: Joseph.History.last_seq(first.id) + 1,
        type: "user_notified",
        sender: "server",
        payload: %{"message" => "needle written late"}
      })

      Masks.sweep()
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view) |> search("needle")
      assert text(view, "#history-search-misplaced") =~ "conversation 1"
      assert text(view, "#history-search-partial") =~ "to see its messages in order"
      refute text(view, "#history-search-partial") =~ "The search stopped"
      assert found?(view, "#history-search-in-1")
    end

    test "a search that stopped at its limit says so, even where it also met a late message", %{
      conn: conn,
      session: first
    } do
      say(first, "needle in the first")
      second = reset()
      say(second, "needle in the second")

      for text <- ["needle written late" | Enum.map(1..5, &"Hay #{&1}")] do
        Joseph.Repo.insert!(%Sessions.Event{
          session_id: first.id,
          seq: Joseph.History.last_seq(first.id) + 1,
          type: "user_notified",
          sender: "server",
          payload: %{"message" => text}
        })
      end

      budget = Joseph.History.last_seq(second.id) + 7
      Application.put_env(:joseph, :history_scan_events, budget)
      on_exit(fn -> Application.delete_env(:joseph, :history_scan_events) end)

      Masks.sweep()
      {:ok, view, _html} = live(conn, ~p"/")
      toggle(view) |> search("needle")
      assert text(view, "#history-search-partial") =~ "The search stopped"
      assert text(view, "#history-search-partial") =~ "to go further back"
      assert found?(view, "#history-search-in-1")
    end
  end

  describe "the old list's address" do
    test "opens the overlay over the dashboard, keeping a search and a page", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/history")) == "/?history=1"
      assert redirected_to(get(conn, ~p"/history?page=3")) == "/?history=1&history_page=3"

      assert redirected_to(get(conn, ~p"/history?q=photo+backup&in=2")) ==
               "/?history=1&history_q=photo+backup&history_in=2"

      # A page means nothing beside a search, and a scope nothing without one.
      assert redirected_to(get(conn, ~p"/history?q=x&page=2")) == "/?history=1&history_q=x"
      assert redirected_to(get(conn, ~p"/history?in=2")) == "/?history=1"
    end

    @tag :logged_out
    test "needs a logged-in browser", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/history")) == "/login"
    end
  end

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
end
