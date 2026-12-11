defmodule JosephWeb.HistoryLive do
  @moduledoc """
  The History page: every conversation with Joseph (`Joseph.History`),
  newest first, and one of them read-only in the same style as the
  conversation on the dashboard.

  `/history` lists the conversations twenty to a page (`?page=2`) and
  searches the messages of all of them (`?q=`). `/history/<number>` shows
  one; `?at=<seq>` scrolls to a message, which is where a search hit
  leads. The conversation in use is listed too, and its page follows it
  as messages arrive.
  """

  use JosephWeb, :live_view

  import JosephWeb.ConversationComponents, only: [bubble: 1, message: 2]

  alias Joseph.History
  alias Joseph.Reactions
  alias Joseph.Sessions

  @per_page 20

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "History")
     |> assign(:conversation, nil)
     |> assign(:subscribed, nil)}
  end

  @impl true
  def handle_params(%{"number" => number} = params, _uri, socket) do
    with {number, ""} <- Integer.parse(number),
         %{} = conversation <- History.get(number) do
      {:noreply, show(socket, conversation, params["at"])}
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

    socket =
      socket
      |> unsubscribe()
      |> assign(:conversation, nil)
      |> assign(:query, query)
      |> assign(:search_form, to_form(%{"q" => query}, as: :search))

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
            page_title: "History"
          )
        end
      else
        {hits, more?} = History.search(query, limit: 50)

        assign(socket,
          page: 1,
          page_count: 1,
          total: 0,
          conversations: [],
          hits: hits,
          more_hits?: more?,
          page_title: "History: #{query}"
        )
      end

    {:noreply, socket}
  end

  defp page_number(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp show(socket, conversation, at) do
    events = Sessions.list_events(conversation.id)
    reactions = Reactions.of(events)

    items =
      for event <- events, item = item(event, reactions), do: item

    at =
      case Integer.parse(to_string(at)) do
        {seq, ""} -> if Enum.any?(items, &(&1.id == seq)), do: seq
        _ -> nil
      end

    socket
    |> unsubscribe()
    |> subscribe(conversation, events |> List.last() |> then(&((&1 && &1.seq) || 0)))
    |> assign(:conversation, conversation)
    |> assign(:at, at)
    |> assign(:item_count, length(items))
    |> assign(:previous, conversation.number > 1 && conversation.number - 1)
    |> assign(:next, History.get(conversation.number + 1) && conversation.number + 1)
    |> assign(:page_title, "Conversation #{conversation.number}")
    |> stream(:messages, items, reset: true)
  end

  # A message, or a mark where the conversation was compacted.
  defp item(%{type: "compacted"} = event, _reactions),
    do: %{id: event.seq, who: :compacted, at: event.inserted_at}

  defp item(event, reactions), do: message(event, reactions)

  # The conversation in use goes on, so its page follows it.
  defp subscribe(socket, %{ended: "current", id: id}, last_seq) do
    if connected?(socket) do
      {:ok, _since} = Sessions.subscribe(id, last_seq)
      assign(socket, :subscribed, id)
    else
      socket
    end
  end

  defp subscribe(socket, _conversation, _last_seq), do: socket

  defp unsubscribe(%{assigns: %{subscribed: id}} = socket) when is_binary(id) do
    Sessions.unsubscribe(id)
    assign(socket, :subscribed, nil)
  end

  defp unsubscribe(socket), do: socket

  @impl true
  def handle_event("search", %{"search" => %{"q" => query}}, socket) do
    {:noreply, push_patch(socket, to: history_path(1, query))}
  end

  @impl true
  def handle_info(
        {:session_event, %{session_id: id} = event},
        %{assigns: %{subscribed: id}} = socket
      ) do
    socket =
      case {item(event, %{}), Reactions.target(event)} do
        {nil, nil} ->
          socket

        {nil, {seq, _reaction}} ->
          # A reaction draws its message again, with the reactions as they
          # are now.
          events = Sessions.list_events(id)

          case Enum.find(events, &(&1.seq == seq)) do
            nil -> socket
            message -> stream_insert(socket, :messages, item(message, Reactions.of(events)))
          end

        {item, _} ->
          socket |> update(:item_count, &(&1 + 1)) |> stream_insert(:messages, item)
      end

    socket =
      if event.type == "status_changed",
        do: assign(socket, :conversation, History.get(socket.assigns.conversation.number)),
        else: socket

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp history_path(page, query) do
    params =
      [page: page > 1 && page, q: query != "" && query]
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
              :if={@hits == []}
              id="history-no-hits"
              class="glass glass-card p-5 text-sm text-ink-muted"
            >
              No message holds every word of “{@query}”.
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
            <span>{messages_label(@conversation.messages)}</span>
            <span :if={@conversation.compactions > 0} aria-hidden="true">·</span>
            <span :if={@conversation.compactions > 0}>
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
              :if={@item_count > 3}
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

        <%!-- The messages lie on the page as they do on the dashboard. A
        search hit's message is scrolled to and marked (`ScrollTarget`). --%>
        <div
          id="history-messages"
          phx-update="stream"
          phx-hook="ScrollTarget"
          data-target={@at && "messages-#{@at}"}
          aria-label={"Messages of conversation #{@conversation.number}"}
          class="space-y-3.5 px-1 pb-4"
        >
          <p
            id="history-messages-empty"
            class="glass glass-card hidden p-5 text-sm text-ink-muted only:block"
          >
            Nothing was said in this conversation.
          </p>
          <div
            :for={{id, item} <- @streams.messages}
            id={id}
            data-own={item.who == :user}
            data-target={to_string(item.id == @at)}
            class={[
              "flex scroll-mt-24",
              item.who == :user && "justify-end",
              item.who == :compacted && "justify-center"
            ]}
          >
            <p
              :if={item.who == :compacted}
              class="glass-chip text-[11px]"
              title="The harness replaced the conversation so far with a summary here."
            >
              <.icon name="hero-arrows-pointing-in-mini" class="size-3.5" /> Compacted
              <.clock id={"#{id}-at"} at={item.at} />
            </p>
            <.bubble :if={item.who != :compacted} id={id} message={item} readonly />
          </div>
        </div>
        <span id="history-end-mark" class="block scroll-mt-24"></span>
      </div>
      <.image_viewer />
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
