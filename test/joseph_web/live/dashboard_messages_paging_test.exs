defmodule JosephWeb.DashboardMessagesPagingTest do
  # The conversation drawn a page at a time: the latest hundred messages of
  # what the filter shows, and a hundred more above them for each press of
  # the line at the head of the list.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics

  setup do
    stop_sessions_on_exit()
    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: coordinator}
  end

  defp joseph(coordinator), do: Sessions.get_session(coordinator.id)

  defp say(coordinator, text, topics \\ ["General"], about \\ nil) do
    {:ok, event} = Tasks.notify_user(joseph(coordinator), text, about, nil, topics)
    event.seq
  end

  # `count` messages from Joseph, as their numbers in order.
  defp fill(coordinator, count, topics \\ ["General"], about \\ nil) do
    for i <- 1..count, do: say(coordinator, "Message #{i}", topics, about)
  end

  defp user_says(coordinator, text) do
    {:ok, _} = Coordinator.send_message(text)

    Enum.find_value(Sessions.list_events(coordinator.id), fn
      %{type: "input_queued", seq: seq, payload: %{"text" => ^text}} -> seq
      %{type: "input_queued", seq: seq, payload: %{"body" => ^text}} -> seq
      _ -> nil
    end)
  end

  # The ids of the list's items, in the order they are on the page.
  defp items(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#messages > [id^=messages-]:not(#messages-empty)")
    |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
  end

  # The numbers of the messages on the page, in order.
  defp on_page(view) do
    for "messages-" <> seq <- items(view), seq != "earlier", do: String.to_integer(seq)
  end

  defp earlier(view), do: view |> element("#messages-earlier-button") |> render_click()

  test "a short conversation is drawn whole, with no line to load more", %{
    conn: conn,
    coordinator: coordinator
  } do
    seqs = fill(coordinator, 3)
    {:ok, view, _html} = live(conn, ~p"/")

    assert on_page(view) == seqs
    refute has_element?(view, "#messages-earlier")
    assert has_element?(view, ~s(#messages[data-earlier="false"]))
  end

  test "the latest hundred messages are drawn, and each press loads a hundred before them",
       %{conn: conn, coordinator: coordinator} do
    seqs = fill(coordinator, 230)
    {:ok, view, html} = live(conn, ~p"/")

    # The page as it is first sent holds the same hundred.
    assert html =~ "Message 230"
    assert html =~ "Message 131"
    refute html =~ "Message 130<"

    assert on_page(view) == Enum.take(seqs, -100)
    assert hd(items(view)) == "messages-earlier"
    assert has_element?(view, "#messages-earlier[data-motion-skip] button", "Earlier messages")
    assert has_element?(view, ~s(#messages[data-earlier="true"]))

    earlier(view)
    assert on_page(view) == Enum.take(seqs, -200)
    # The line is first again, above what was added.
    assert hd(items(view)) == "messages-earlier"
    # Nothing moves as it does for a new message.
    assert has_element?(view, ~s(#messages[data-motion="off"]))

    assert has_element?(
             view,
             "#conversation-filter-status",
             "Showing the latest 200 of 230 messages."
           )

    # ScrollBottom presses the line as the reader nears it, and says so. A
    # screen reader is told nothing of that.
    render_click(element(view, "#messages-earlier-button"), %{"by" => "scroll"})
    assert on_page(view) == seqs
    refute has_element?(view, "#messages-earlier")
    assert has_element?(view, ~s(#messages[data-earlier="false"]))
    refute has_element?(view, "#conversation-filter-status", "230 of 230")
  end

  test "a new message joins the end, and the page stays as far back as it was", %{
    conn: conn,
    coordinator: coordinator
  } do
    seqs = fill(coordinator, 120)
    {:ok, view, _html} = live(conn, ~p"/")

    new = say(coordinator, "One more")
    assert on_page(view) == Enum.take(seqs, -100) ++ [new]
    assert hd(items(view)) == "messages-earlier"
    assert has_element?(view, ~s(#messages[data-motion="on"]))

    earlier(view)
    assert on_page(view) == seqs ++ [new]
    refute has_element?(view, "#messages-earlier")
  end

  test "a topic's messages are paged in the same way, and all of them can be reached", %{
    conn: conn,
    coordinator: coordinator
  } do
    # Two topics by turns: 130 messages about the garden among 195.
    seqs =
      for i <- 1..195 do
        topic = if rem(i, 3) == 0, do: "Taxes", else: "Garden"
        {topic, say(coordinator, "Message #{i}", [topic])}
      end

    garden = for {"Garden", seq} <- seqs, do: seq
    id = Enum.find_value(Topics.list(coordinator.id), &(&1.name == "Garden" && &1.id))
    {:ok, view, _html} = live(conn, ~p"/?topic=#{id}")

    assert length(garden) == 130
    assert on_page(view) == Enum.take(garden, -100)
    # The count is of everything the topic holds, not of what is drawn.
    assert has_element?(
             view,
             "#conversation-filter-status",
             "Showing 130 messages in the topic Garden."
           )

    earlier(view)
    assert on_page(view) == garden
    refute has_element?(view, "#messages-earlier")

    # Back in the whole conversation the page is its latest hundred again.
    render_patch(view, ~p"/")
    assert on_page(view) == seqs |> Enum.map(&elem(&1, 1)) |> Enum.take(-100)
    assert has_element?(view, "#messages-earlier")
  end

  test "a task's messages are paged in the same way", %{conn: conn, coordinator: coordinator} do
    task = create_session(%{name: "fix-login"})
    about = fill(coordinator, 105, ["General"], task.id)
    _other = fill(coordinator, 5)
    {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")

    assert on_page(view) == Enum.take(about, -100)
    earlier(view)
    assert on_page(view) == about
  end

  test "a reaction to a message before the page draws nothing, and shows once it is loaded", %{
    conn: conn,
    coordinator: coordinator
  } do
    question = user_says(coordinator, "Shall I go on?")
    seqs = fill(coordinator, 110)
    {:ok, view, _html} = live(conn, ~p"/")
    assert on_page(view) == Enum.take(seqs, -100)

    {:ok, _} = Reactions.react_to_user(joseph(coordinator), "👍")
    # A stream would have put it at the end.
    assert on_page(view) == Enum.take(seqs, -100)
    refute has_element?(view, "#messages-#{question}")

    earlier(view)
    assert on_page(view) == [question | seqs]
    assert has_element?(view, "#messages-#{question}-reaction", "👍")

    # On the page, it is drawn again in its place.
    {:ok, _} = Reactions.react_to_user(joseph(coordinator), "🙏")
    assert on_page(view) == [question | seqs]
    assert has_element?(view, "#messages-#{question}-reaction", "🙏")
  end

  test "a message filed under the topic in view, from before the page, is counted and not drawn",
       %{conn: conn, coordinator: coordinator} do
    stray = say(coordinator, "About the fence", ["Taxes"])
    garden = fill(coordinator, 100, ["Garden"])
    id = Enum.find_value(Topics.list(coordinator.id), &(&1.name == "Garden" && &1.id))
    {:ok, view, _html} = live(conn, ~p"/?topic=#{id}")

    assert on_page(view) == garden
    refute has_element?(view, "#messages-earlier")

    {:ok, _} = Topics.move(joseph(coordinator), [stray], ["Garden"])
    # It is before the page, so the line to load it appears.
    assert on_page(view) == garden
    assert hd(items(view)) == "messages-earlier"

    earlier(view)
    assert on_page(view) == [stray | garden]
    refute has_element?(view, "#messages-earlier")

    # Moved out again, it leaves the page.
    {:ok, _} = Topics.move(joseph(coordinator), [stray], ["Taxes"])
    assert on_page(view) == garden
  end

  test "a topic renamed leaves a reader who went back where they are", %{
    conn: conn,
    coordinator: coordinator
  } do
    seqs = fill(coordinator, 150, ["Garden"])
    {:ok, view, _html} = live(conn, ~p"/")
    earlier(view)
    assert on_page(view) == seqs

    {:ok, _} = Topics.rename(joseph(coordinator), "Garden", "Garden and yard")
    assert on_page(view) == seqs
    assert has_element?(view, "#messages-#{hd(seqs)}-topics", "Garden and yard")
  end

  describe "a reply's quote that leads to a message before the page" do
    test "loads the messages back to it, with a few before it", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 150)
      target = Enum.at(seqs, 20)
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#messages-#{target}")

      render_hook(view, "show_message", %{"seq" => target})
      assert_push_event(view, "messages:show", %{seq: ^target, shown: true})
      assert on_page(view) == Enum.drop(seqs, 15)
      assert hd(items(view)) == "messages-earlier"
    end

    test "loads nothing for a message that is on the page", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 120)
      target = List.last(seqs)
      {:ok, view, _html} = live(conn, ~p"/")

      render_hook(view, "show_message", %{"seq" => target})
      assert_push_event(view, "messages:show", %{seq: ^target, shown: true})
      assert on_page(view) == Enum.take(seqs, -100)
    end

    test "says so when the filter does not show the message, and loads nothing", %{
      conn: conn,
      coordinator: coordinator
    } do
      other = say(coordinator, "About the fence", ["Taxes"])
      garden = fill(coordinator, 120, ["Garden"])
      id = Enum.find_value(Topics.list(coordinator.id), &(&1.name == "Garden" && &1.id))
      {:ok, view, _html} = live(conn, ~p"/?topic=#{id}")

      render_hook(view, "show_message", %{"seq" => other})
      assert_push_event(view, "messages:show", %{seq: ^other, shown: false})
      assert on_page(view) == Enum.take(garden, -100)

      # Nor for something that is no number at all.
      render_hook(view, "show_message", %{"seq" => "12; drop"})
      assert on_page(view) == Enum.take(garden, -100)
    end
  end

  describe "a page that connects again" do
    # The place the page would send as it joins again: what its list of
    # messages carries, as assets/js/place.js reads it.
    defp place(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#messages[data-place]")
      |> LazyHTML.attribute("data-place")
      |> List.first()
    end

    defp rejoin(conn, place, path \\ ~p"/") do
      {:ok, view, _html} = conn |> put_connect_params(%{"place" => place}) |> live(path)
      view
    end

    test "keeps the messages a reader went back to, and adds what came meanwhile", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 230)
      # The page as it is first sent has no place yet, so the first
      # connection draws the latest page as it always did.
      refute conn |> get(~p"/") |> html_response(200) =~ "data-place"
      {:ok, view, _html} = live(conn, ~p"/")
      earlier(view)
      assert on_page(view) == Enum.take(seqs, -200)
      place = place(view)
      assert place == "dashboard:#{coordinator.id}:#{Enum.at(seqs, 30)}"

      new = say(coordinator, "Said while the page was away")
      again = rejoin(conn, place)
      assert on_page(again) == Enum.take(seqs, -200) ++ [new]
      assert hd(items(again)) == "messages-earlier"
      # It joins again from the same place the next time too.
      assert place(again) == place
      # And goes further back from there.
      earlier(again)
      assert on_page(again) == seqs ++ [new]
    end

    test "shows a reader at the end what came while the page was away", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 120)
      {:ok, view, _html} = live(conn, ~p"/")
      place = place(view)

      new = fill(coordinator, 30)
      again = rejoin(conn, place)
      assert on_page(again) == Enum.take(seqs, -100) ++ new
    end

    test "keeps a place under a topic, and one a reply's quote led to", %{
      conn: conn,
      coordinator: coordinator
    } do
      garden = fill(coordinator, 150, ["Garden"])
      fill(coordinator, 20, ["Taxes"])
      id = Enum.find_value(Topics.list(coordinator.id), &(&1.name == "Garden" && &1.id))
      {:ok, view, _html} = live(conn, ~p"/?topic=#{id}")
      assert on_page(view) == Enum.take(garden, -100)

      render_hook(view, "show_message", %{"seq" => Enum.at(garden, 20)})
      assert on_page(view) == Enum.drop(garden, 15)

      again = rejoin(conn, place(view), ~p"/?topic=#{id}")
      assert on_page(again) == Enum.drop(garden, 15)
    end

    test "draws the latest page when the place is more than a thousand messages back", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 1002)

      # A thousand messages are drawn.
      again = rejoin(conn, "dashboard:#{coordinator.id}:#{Enum.at(seqs, 2)}")
      assert on_page(again) == Enum.drop(seqs, 2)

      # One more is past what a page may ask for.
      again = rejoin(conn, "dashboard:#{coordinator.id}:#{Enum.at(seqs, 1)}")
      assert on_page(again) == Enum.take(seqs, -100)
      assert place(again) == "dashboard:#{coordinator.id}:#{Enum.at(seqs, -100)}"
    end

    test "takes no place from another conversation, another page or a made-up value", %{
      conn: conn,
      coordinator: coordinator
    } do
      seqs = fill(coordinator, 120)
      latest = Enum.take(seqs, -100)
      first = hd(seqs)

      for place <- [
            "dashboard:#{Ecto.UUID.generate()}:#{first}",
            "history:#{coordinator.id}:#{first}",
            "dashboard:#{coordinator.id}:#{first}; drop",
            "dashboard:#{coordinator.id}:-5",
            # Review of #299, point 1: a number SQLite cannot hold.
            "dashboard:#{coordinator.id}:9223372036854775808",
            "dashboard:#{coordinator.id}",
            String.duplicate("dashboard:", 1000),
            first,
            %{"dashboard" => first},
            ["dashboard", coordinator.id, first]
          ] do
        assert on_page(rejoin(conn, place)) == latest
      end

      # The same number in a conversation begun since then names nothing.
      {:ok, view, _html} = live(conn, ~p"/")
      earlier(view)
      place = place(view)
      view |> element("#new-conversation") |> render_click()
      new = Sessions.coordinator()
      fresh = fill(new, 120)
      assert on_page(rejoin(conn, place)) == Enum.take(fresh, -100)
    end
  end

  test "a new conversation starts from its own first page", %{
    conn: conn,
    coordinator: coordinator
  } do
    fill(coordinator, 120)
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#messages-earlier")

    view |> element("#new-conversation") |> render_click()
    assert on_page(view) == []
    refute has_element?(view, "#messages-earlier")
    assert has_element?(view, ~s(#messages[data-earlier="false"]))
  end
end
