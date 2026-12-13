defmodule JosephWeb.HistoryLive do
  @moduledoc """
  The History page: every conversation with Joseph (`Joseph.History`),
  newest first, and one of them read-only in the same style as the
  conversation on the dashboard.

  `/history` lists the conversations twenty to a page (`?page=2`) and
  searches the messages of all of them (`?q=`), or of one (`&in=<number>`,
  which a search that stopped short offers). `/history/<number>` shows
  one; `?at=<seq>` scrolls to a message, which is where a search hit
  leads. A conversation page reads a window of at most 200 messages by
  `seq` (`Joseph.History.window/2`), with buttons that load the ones
  before and after it, and holds 400 at most: past that, the messages at
  the far end leave the page (the stream's `limit`) and its button
  brings them back. The conversation in use is listed too, and its page
  follows it as messages arrive: it subscribes before it reads anything,
  reads up to the event it read last, and takes the events after that
  from the subscription, so none is missed or drawn twice. Its header
  counts those events itself, and follows how it ended and whether a
  later conversation has begun; an ended conversation's page stops
  following once the later one has begun.
  """

  use JosephWeb, :live_view

  import JosephWeb.ConversationComponents, only: [bubble: 1, marker: 1, message: 2]

  alias Joseph.History
  alias Joseph.Reactions
  alias Joseph.Sessions

  @per_page 20
  # The most messages a conversation page reads at once, the most on
  # either side of the one `?at=` names, and the most it holds: past that,
  # the messages furthest from the ones just added leave the page, and the
  # Earlier or Later button brings them back.
  @window 200
  @around 100
  @max_items 400
  # How many conversations a search that stopped short offers to search
  # one by one.
  @offered 5

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "History")
     |> assign(:conversation, nil)
     |> assign(:subscribed, false)}
  end

  @impl true
  def handle_params(%{"number" => number} = params, _uri, socket) do
    with {number, ""} <- Integer.parse(number),
         true <- History.exists?(number) do
      {:noreply, show(socket, number, params["at"])}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "There is no such conversation.")
         |> push_navigate(to: ~p"/history")}
    end
  end

  def handle_params(params, _uri, socket) do
    query = params["q"] |> to_string() |> String.trim() |> String.slice(0, 200)
    page = page_number(params["page"])
    scope = scope(params["in"])

    socket =
      socket
      |> unsubscribe()
      |> assign(:conversation, nil)
      |> assign(:query, query)
      |> assign(:scope, scope)
      |> assign(:search_form, to_form(%{"q" => query, "in" => scope}, as: :search))

    socket =
      if query == "" do
        {conversations, total} =
          History.list(limit: @per_page, offset: (page - 1) * @per_page)

        page_count = max(div(total + @per_page - 1, @per_page), 1)

        if page > page_count and total > 0 do
          push_patch(socket, to: history_path(page_count, ""))
        else
          assign(socket,
            page: page,
            page_count: page_count,
            total: total,
            conversations: conversations,
            hits: [],
            more_hits?: false,
            complete?: true,
            stopped?: false,
            unsearched: [],
            misplaced: [],
            too_many_words?: false,
            page_title: "History"
          )
        end
      else
        search(socket, query, scope)
      end

    {:noreply, socket}
  end

  defp search(socket, query, scope) do
    case History.search(query, limit: 50, conversation: scope, raw: true) do
      {:error, :not_found} ->
        socket
        |> put_flash(:error, "There is no conversation #{scope}.")
        |> push_patch(to: history_path(1, query))

      result ->
        found =
          case result do
            {:ok, found} ->
              Map.put(found, :too_many_words, false)

            {:error, :too_many_words} ->
              %{
                hits: [],
                more: false,
                complete: true,
                unsearched: [],
                unfinished: [],
                misplaced: []
              }
          end

        assign(socket,
          page: 1,
          page_count: 1,
          total: 0,
          conversations: [],
          hits: found.hits,
          more_hits?: found.more,
          complete?: found.complete,
          # It stopped at its limit of events, whether or not it also met
          # messages whose place it cannot tell.
          stopped?: found.unfinished != [],
          unsearched: found.unsearched |> List.delete(scope) |> Enum.take(@offered),
          misplaced: found.misplaced,
          too_many_words?: Map.get(found, :too_many_words, true),
          page_title: "History: #{query}"
        )
    end
  end

  defp conversations_text([number]), do: "conversation #{number}"

  defp conversations_text(numbers) do
    {rest, [last]} = Enum.split(numbers, -1)
    "conversations #{Enum.join(rest, ", ")} and #{last}"
  end

  defp page_number(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp scope(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  # A conversation page. It subscribes before it reads anything, so that
  # nothing that happens while it reads is missed: the conversation, the
  # later one, the log up to the event it read last, and the counts up to
  # that same event. Each event after that comes from the subscription,
  # and the page counts it on its own.
  defp show(socket, number, at) do
    socket = unsubscribe(socket)
    connected? = connected?(socket)
    if connected?, do: Sessions.subscribe_all()

    conversation = History.get(number)
    next = next_number(number)
    live? = connected? and following?(conversation, next)
    if connected? and not live?, do: Sessions.unsubscribe_all()

    through = History.last_seq(conversation.id)
    conversation = Map.merge(conversation, History.counts(conversation.id, through))

    {events, reactions, earlier?, later?} =
      case Integer.parse(to_string(at)) do
        {seq, ""} ->
          back =
            History.window(conversation.id, before: seq + 1, limit: @around, through: through)

          on = History.window(conversation.id, after: seq, limit: @around, through: through)

          {back.events ++ on.events, Map.merge(back.reactions, on.reactions), back.earlier,
           on.later}

        _ ->
          window = History.window(conversation.id, limit: @window, through: through)
          {window.events, window.reactions, window.earlier, window.later}
      end

    items = for event <- events, item = message(event, reactions), do: item

    at =
      case Integer.parse(to_string(at)) do
        {seq, ""} -> if Enum.any?(items, &(&1.id == seq)), do: seq
        _ -> nil
      end

    socket =
      socket
      |> assign(:subscribed, live?)
      |> assign(:conversation, conversation)
      |> assign(:at, at)
      |> assign(:shown, Enum.map(items, & &1.id))
      |> assign(:item_count, length(items))
      |> assign(:first_seq, events |> List.first() |> then(&(&1 && &1.seq)))
      |> assign(:last_seq, events |> List.last() |> then(&(&1 && &1.seq)))
      |> assign(:earlier?, earlier?)
      |> assign(:later?, later?)
      |> assign(:seen, through)
      |> assign(:previous, number > 1 && number - 1)
      |> assign(:next, next)
      |> assign(:page_title, "Conversation #{number}")
      |> stream(:messages, items, reset: true)

    # What was written while the page read: a window of it at most, since
    # the rest comes from the subscription.
    if live? do
      conversation.id
      |> Sessions.list_events(after_seq: through, limit: @window)
      |> Enum.reduce(socket, &follow(&2, &1))
    else
      socket
    end
  end

  defp next_number(number), do: if(History.exists?(number + 1), do: number + 1)

  # Whether a conversation page has anything to follow: the conversation
  # is in use, or it has ended and the page waits for the next to begin.
  defp following?(conversation, next), do: conversation.ended == "current" or next == nil

  defp unsubscribe(%{assigns: %{subscribed: true}} = socket) do
    Sessions.unsubscribe_all()
    assign(socket, :subscribed, false)
  end

  defp unsubscribe(socket), do: socket

  # Stops following once there is nothing left to follow.
  defp settle(socket) do
    %{conversation: conversation, next: next} = socket.assigns
    if following?(conversation, next), do: socket, else: unsubscribe(socket)
  end

  @impl true
  def handle_event("search", %{"search" => %{"q" => query} = search}, socket) do
    {:noreply, push_patch(socket, to: history_path(1, query, scope(search["in"])))}
  end

  def handle_event("earlier", _params, %{assigns: %{conversation: %{}}} = socket) do
    %{conversation: conversation, first_seq: first, seen: seen} = socket.assigns
    window = History.window(conversation.id, before: first, limit: @window, through: seen)
    items = for event <- window.events, item = message(event, window.reactions), do: item

    {:noreply,
     socket
     |> assign(:earlier?, window.earlier)
     |> assign(:first_seq, (List.first(window.events) || %{seq: first}).seq)
     |> prepend(items)}
  end

  def handle_event("later", _params, %{assigns: %{conversation: %{}}} = socket) do
    %{conversation: conversation, last_seq: last, seen: seen} = socket.assigns
    window = History.window(conversation.id, after: last, limit: @window, through: seen)
    items = for event <- window.events, item = message(event, window.reactions), do: item

    {:noreply,
     socket
     |> assign(:later?, window.later)
     |> assign(:last_seq, (List.last(window.events) || %{seq: last}).seq)
     |> append(items)}
  end

  # Older messages go in at the top. Past `@max_items`, the newest leave
  # the page, and the Later button brings them back.
  defp prepend(socket, items) do
    {kept, dropped} = Enum.split(Enum.map(items, & &1.id) ++ socket.assigns.shown, @max_items)

    socket =
      socket
      |> assign(:shown, kept)
      |> assign(:item_count, length(kept))
      |> stream(:messages, Enum.reverse(items), at: 0, limit: @max_items)

    if dropped == [],
      do: socket,
      else: socket |> assign(:later?, true) |> assign(:last_seq, List.last(kept))
  end

  # Newer messages go in at the bottom. Past `@max_items`, the oldest
  # leave the page, and the Earlier button brings them back.
  defp append(socket, items) do
    ids = socket.assigns.shown ++ Enum.map(items, & &1.id)
    {dropped, kept} = Enum.split(ids, max(length(ids) - @max_items, 0))

    socket =
      socket
      |> assign(:shown, kept)
      |> assign(:item_count, length(kept))
      |> stream(:messages, items, limit: -@max_items)

    if dropped == [],
      do: socket,
      else: socket |> assign(:earlier?, true) |> assign(:first_seq, hd(kept))
  end

  @impl true
  def handle_info(
        {:session_event, %{session_id: id, seq: seq} = event},
        %{assigns: %{subscribed: true, conversation: %{id: id}, seen: seen}} = socket
      ) do
    {:noreply, if(seq > seen, do: follow(socket, event), else: socket)}
  end

  # Another conversation began: after a reset, or the first message after
  # a failure. The link to the later one may now have somewhere to go, and
  # an ended conversation's page has nothing more to wait for.
  def handle_info(
        {:session_event, %{type: "session_created", payload: payload}},
        %{assigns: %{subscribed: true, next: nil, conversation: conversation}} = socket
      ) do
    if (payload["kind"] || payload[:kind]) == "coordinator",
      do: {:noreply, socket |> assign(:next, next_number(conversation.number)) |> settle()},
      else: {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # One new event of the conversation on the page. The header's counts
  # follow the events themselves; nothing is counted again.
  defp follow(socket, event) do
    socket = assign(socket, :seen, event.seq)

    socket =
      case {message(event, %{}), Reactions.target(event)} do
        {nil, nil} ->
          socket

        {nil, {seq, _reaction}} ->
          redraw(socket, seq)

        {_item, _} when socket.assigns.later? ->
          # The page is on an earlier window, so the message waits for the
          # button that loads what comes after it.
          socket

        {item, _} ->
          socket
          |> update(:first_seq, &(&1 || event.seq))
          |> assign(:last_seq, event.seq)
          |> append([item])
      end

    cond do
      event.type == "status_changed" ->
        conversation = History.refresh(socket.assigns.conversation)

        socket
        |> assign(:conversation, conversation)
        |> assign(:next, next_number(conversation.number))
        |> settle()

      event.type == "compacted" ->
        update(socket, :conversation, &%{&1 | compactions: &1.compactions + 1})

      counts_as_message?(event) ->
        update(socket, :conversation, &%{&1 | messages: &1.messages + 1})

      true ->
        socket
    end
  end

  # As `Joseph.History` counts messages: what the user typed, not a
  # reaction they chose, and what Joseph said.
  defp counts_as_message?(%{type: "user_notified"}), do: true

  defp counts_as_message?(%{type: "input_queued", sender: "user"} = event),
    do: not Reactions.reaction?(event)

  defp counts_as_message?(_event), do: false

  # A reaction draws its message again, with the reactions as they are now,
  # if the message is on the page.
  defp redraw(socket, seq) do
    %{conversation: %{id: id}, shown: shown} = socket.assigns

    with true <- seq in shown,
         %{} = event <- Sessions.get_event(id, seq),
         %{} = item <- message(event, History.reactions_for(id, [seq])) do
      stream_insert(socket, :messages, item)
    else
      _ -> socket
    end
  end

  defp history_path(page, query, scope \\ nil) do
    params =
      [page: page > 1 && page, q: query != "" && query, in: query != "" && scope]
      |> Enum.filter(fn {_key, value} -> value end)

    if params == [], do: ~p"/history", else: ~p"/history?#{params}"
  end

  @impl true
  def render(%{conversation: nil} = assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:history}>
      <div class="mx-auto max-w-3xl space-y-4">
        <div class="glass glass-card p-5">
          <h1 class="text-lg font-bold tracking-tight">History</h1>
          <p class="mt-1 text-sm text-ink-muted">
            Every conversation with Joseph. Resetting the conversation starts a new one and keeps
            the old one here. Joseph can read them too.
          </p>
          <.form
            for={@search_form}
            id="history-search"
            phx-submit="search"
            phx-change="search"
            role="search"
            class="mt-4"
          >
            <input :if={@scope} type="hidden" name={@search_form[:in].name} value={@scope} />
            <label for="history-search-input" class="sr-only">Search the conversations</label>
            <div class="relative">
              <.icon
                name="hero-magnifying-glass-mini"
                class="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-ink-faint"
              />
              <input
                type="search"
                id="history-search-input"
                name={@search_form[:q].name}
                value={@search_form[:q].value}
                phx-debounce="300"
                maxlength="200"
                autocomplete="off"
                enterkeyhint="search"
                placeholder="Search every message"
                class="glass-input h-11 w-full rounded-full pl-9 pr-4"
              />
            </div>
          </.form>
        </div>

        <%= if @query != "" do %>
          <section id="history-hits" aria-labelledby="history-hits-title" class="space-y-2">
            <h2 id="history-hits-title" class="px-1 text-sm font-semibold text-ink-muted">
              {hits_label(length(@hits), @more_hits?)}
            </h2>
            <p
              :if={@scope}
              id="history-scope"
              class="flex flex-wrap items-center gap-x-2 px-1 text-xs text-ink-muted"
            >
              <span>In conversation {@scope} alone.</span>
              <.link
                patch={history_path(1, @query)}
                id="history-scope-clear"
                class="text-primary underline"
              >
                Search them all
              </.link>
            </p>
            <p
              :if={@too_many_words?}
              id="history-too-many-words"
              class="glass glass-card p-5 text-sm text-ink-muted"
            >
              A search takes at most {History.limits().max_words} words. Leave out the less telling ones.
            </p>
            <p
              :if={@hits == [] and not @too_many_words?}
              id="history-no-hits"
              class="glass glass-card p-5 text-sm text-ink-muted"
            >
              <%= if @complete? do %>
                No message holds every word of “{@query}”.
              <% else %>
                No message among the newest {History.limits().scan_events} events holds every word of “{@query}”. The search stopped there, so older messages were not searched.
              <% end %>
            </p>
            <ul class="space-y-2">
              <li :for={hit <- @hits} id={"hit-#{hit.conversation}-#{hit.seq}"}>
                <.link
                  navigate={~p"/history/#{hit.conversation}?at=#{hit.seq}"}
                  class="glass glass-card block p-4 transition hover:bg-fill focus-visible:outline-2 focus-visible:outline-primary"
                >
                  <p class="flex flex-wrap items-center gap-x-2 text-xs text-ink-muted">
                    <span class="font-semibold text-ink">Conversation {hit.conversation}</span>
                    <span>{if hit.from == "user", do: "You", else: "Joseph"}</span>
                    <.clock id={"hit-#{hit.conversation}-#{hit.seq}-at"} at={hit.at} />
                  </p>
                  <p class="mt-1 break-words text-sm text-ink">
                    <%= for {part, matched?} <- History.snippet(hit.text, hit.words) do %>
                      <mark :if={matched?} class="rounded bg-primary/25 px-0.5 text-ink">
                        {part}
                      </mark>
                      <span :if={!matched?}>{part}</span>
                    <% end %>
                  </p>
                </.link>
              </li>
            </ul>
            <div
              :if={not @complete?}
              id="history-search-partial"
              class="space-y-2 px-1 text-xs text-ink-muted"
            >
              <p :if={@hits != [] and @stopped?}>
                The search stopped after the newest {History.limits().scan_events} events, so older messages were not searched.
              </p>
              <p :if={@misplaced != []} id="history-search-misplaced">
                Some messages in {conversations_text(@misplaced)} were written after their conversation ended or once a later one had begun, as an older release allowed, so where they fall among these results is not known.
              </p>
              <p :if={@unsearched != []}>
                <%= if @stopped? do %>
                  Search one conversation at a time to go further back:
                <% else %>
                  Search one conversation at a time to see its messages in order:
                <% end %>
              </p>
              <p :if={@unsearched == [] and @scope}>
                Only the newest part of conversation {@scope} was searched.
              </p>
              <ul :if={@unsearched != []} class="flex flex-wrap gap-2">
                <li :for={number <- @unsearched}>
                  <.link
                    patch={history_path(1, @query, number)}
                    id={"history-search-in-#{number}"}
                    class="glass-btn min-h-10 text-xs"
                  >
                    Conversation {number}
                  </.link>
                </li>
              </ul>
            </div>
          </section>
        <% else %>
          <section id="history-list" aria-label="Conversations" class="space-y-2">
            <p
              :if={@total == 0}
              id="history-empty"
              class="glass glass-card p-5 text-sm text-ink-muted"
            >
              There are no conversations yet.
            </p>
            <ul id="conversations" class="space-y-2">
              <li :for={c <- @conversations} id={"conversation-#{c.number}"}>
                <.link
                  navigate={~p"/history/#{c.number}"}
                  class="glass glass-card group block p-4 transition hover:bg-fill focus-visible:outline-2 focus-visible:outline-primary"
                >
                  <div class="flex items-start gap-3">
                    <span class="mt-0.5 shrink-0 font-mono text-xs font-semibold text-ink-muted tabular-nums">
                      #{c.number}
                    </span>
                    <div class="min-w-0 flex-1">
                      <p class={[
                        "line-clamp-2 break-words text-sm font-semibold group-hover:underline",
                        !c.title && "italic text-ink-muted"
                      ]}>
                        {c.title || "Nothing from you in this one"}
                      </p>
                      <p class="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-ink-muted">
                        <.clock id={"conversation-#{c.number}-start"} at={c.started_at} />
                        <span :if={c.ended_at} aria-hidden="true">–</span>
                        <.clock :if={c.ended_at} id={"conversation-#{c.number}-end"} at={c.ended_at} />
                        <span>·</span>
                        <span id={"conversation-#{c.number}-count"}>{messages_label(c.messages)}</span>
                        <span :if={c.compactions > 0} aria-hidden="true">·</span>
                        <span :if={c.compactions > 0}>{compactions_label(c.compactions)}</span>
                      </p>
                    </div>
                    <.ended id={"conversation-#{c.number}-ended"} ended={c.ended} />
                  </div>
                </.link>
              </li>
            </ul>
            <nav
              :if={@page_count > 1}
              id="history-pager"
              aria-label="Pages of conversations"
              class="glass flex items-center justify-between gap-2 p-2 text-xs text-ink-muted"
            >
              <.page_link
                id="history-newer"
                to={@page > 1 && history_path(@page - 1, "")}
                label="Newer conversations"
              >
                <.icon name="hero-chevron-left-mini" class="size-4" /> Newer
              </.page_link>
              <p class="tabular-nums">Page {@page} of {@page_count}</p>
              <.page_link
                id="history-older"
                to={@page < @page_count && history_path(@page + 1, "")}
                label="Older conversations"
              >
                Older <.icon name="hero-chevron-right-mini" class="size-4" />
              </.page_link>
            </nav>
          </section>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:history}>
      <div class="mx-auto max-w-3xl space-y-4">
        <div id="history-conversation" class="glass glass-card p-4 sm:p-5">
          <div class="flex flex-wrap items-center gap-2">
            <.link
              navigate={~p"/history"}
              id="history-back"
              class="glass-btn glass-btn-quiet glass-btn-icon"
              aria-label="Back to History"
              title="Back to History"
            >
              <.icon name="hero-arrow-left" class="size-5" />
            </.link>
            <h1 class="mr-auto text-lg font-bold tracking-tight">
              Conversation {@conversation.number}
            </h1>
            <.ended id="history-ended" ended={@conversation.ended} />
          </div>
          <p class="mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-ink-muted">
            <span>Started <.clock id="history-start" at={@conversation.started_at} /></span>
            <span :if={@conversation.ended_at} aria-hidden="true">·</span>
            <span :if={@conversation.ended_at}>
              Ended <.clock id="history-end" at={@conversation.ended_at} />
            </span>
            <span aria-hidden="true">·</span>
            <span id="history-count">{messages_label(@conversation.messages)}</span>
            <span :if={@conversation.compactions > 0} aria-hidden="true">·</span>
            <span :if={@conversation.compactions > 0} id="history-compactions">
              {compactions_label(@conversation.compactions)}
            </span>
          </p>
          <div class="mt-3 flex flex-wrap items-center gap-2">
            <.link
              :if={@conversation.ended == "current"}
              navigate={~p"/"}
              id="history-live"
              class="glass-btn glass-btn-primary min-h-10 gap-1.5 text-xs"
            >
              <.icon name="hero-chat-bubble-left-right-mini" class="size-4" /> Go to the conversation
            </.link>
            <a
              :if={@item_count > 3 and not @later?}
              href="#history-end-mark"
              id="history-jump-end"
              class="glass-btn min-h-10 gap-1.5 text-xs"
            >
              <.icon name="hero-arrow-down-mini" class="size-4" /> Latest
            </a>
            <.link
              navigate={~p"/sessions/#{@conversation.id}"}
              id="history-session"
              class="glass-btn min-h-10 gap-1.5 text-xs"
            >
              <.icon name="hero-command-line-mini" class="size-4" /> Session log
            </.link>
            <span class="ml-auto flex gap-2">
              <.page_link
                id="history-previous"
                to={@previous && ~p"/history/#{@previous}"}
                label="Earlier conversation"
                navigate
              >
                <.icon name="hero-chevron-left-mini" class="size-4" /> Earlier
              </.page_link>
              <.page_link
                id="history-next"
                to={@next && ~p"/history/#{@next}"}
                label="Later conversation"
                navigate
              >
                Later <.icon name="hero-chevron-right-mini" class="size-4" />
              </.page_link>
            </span>
          </div>
        </div>

        <div :if={@earlier?} class="flex justify-center">
          <button
            type="button"
            id="history-earlier"
            phx-click="earlier"
            class="glass-btn min-h-10 gap-1.5 text-xs"
          >
            <.icon name="hero-arrow-up-mini" class="size-4" /> Earlier messages
          </button>
        </div>

        <p
          :if={@item_count == 0 and not @earlier? and not @later?}
          id="history-messages-empty"
          class="glass glass-card p-5 text-sm text-ink-muted"
        >
          Nothing was said in this conversation.
        </p>
        <%!-- The messages lie on the page as they do on the dashboard. A
        search hit's message is scrolled to and marked (`ScrollTarget`).
        Nothing else goes inside: the stream's limit counts every child. --%>
        <div
          id="history-messages"
          phx-update="stream"
          phx-hook="ScrollTarget"
          data-target={@at && "messages-#{@at}"}
          aria-label={"Messages of conversation #{@conversation.number}"}
          class="space-y-3.5 px-1 pb-4"
        >
          <div
            :for={{id, item} <- @streams.messages}
            id={id}
            data-own={item.who == :user}
            data-target={to_string(item.id == @at)}
            class={[
              "flex scroll-mt-24",
              item.who == :user && "justify-end",
              item.who == :marker && "justify-center"
            ]}
          >
            <.marker :if={item.who == :marker} id={id} message={item} />
            <.bubble :if={item.who != :marker} id={id} message={item} readonly />
          </div>
        </div>
        <div :if={@later?} class="flex justify-center">
          <button
            type="button"
            id="history-later"
            phx-click="later"
            class="glass-btn min-h-10 gap-1.5 text-xs"
          >
            <.icon name="hero-arrow-down-mini" class="size-4" /> Later messages
          </button>
        </div>
        <span id="history-end-mark" class="block scroll-mt-24"></span>
      </div>
      <.image_viewer />
      <.markdown_viewer />
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :ended, :string, required: true

  defp ended(assigns) do
    ~H"""
    <span id={@id} class="glass-chip shrink-0" data-tone={ended_tone(@ended)}>
      <span :if={@ended == "current"} class="dot" />
      {ended_label(@ended)}
    </span>
    """
  end

  defp ended_label("current"), do: "Current"
  defp ended_label("reset"), do: "Reset"
  defp ended_label("failed"), do: "Failed"
  defp ended_label(_cancelled), do: "Ended"

  defp ended_tone("current"), do: "success"
  defp ended_tone("failed"), do: "error"
  defp ended_tone(_ended), do: nil

  attr :id, :string, required: true
  attr :to, :any, required: true
  attr :label, :string, required: true
  attr :navigate, :boolean, default: false
  slot :inner_block, required: true

  defp page_link(assigns) do
    ~H"""
    <.link
      :if={@to}
      id={@id}
      patch={!@navigate && @to}
      navigate={@navigate && @to}
      aria-label={@label}
      title={@label}
      class="glass-btn min-h-10 gap-1 text-xs"
    >
      {render_slot(@inner_block)}
    </.link>
    <span
      :if={!@to}
      id={@id}
      aria-disabled="true"
      class="glass-btn min-h-10 cursor-default gap-1 text-xs opacity-45 hover:bg-fill active:scale-100"
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp messages_label(1), do: "1 message"
  defp messages_label(n), do: "#{n} messages"

  defp compactions_label(1), do: "compacted once"
  defp compactions_label(n), do: "compacted #{n} times"

  defp hits_label(0, _more?), do: "No messages found"
  defp hits_label(1, _more?), do: "1 message found"
  defp hits_label(n, true), do: "The latest #{n} messages found"
  defp hits_label(n, false), do: "#{n} messages found"
end
