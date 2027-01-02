defmodule JosephWeb.HistoryLive do
  @moduledoc """
  The History reader: one conversation with Joseph (`Joseph.History`),
  read-only, in the same style as the conversation on the dashboard. The
  list of conversations and the search are the history overlay
  (`JosephWeb.HistoryComponent`), over every page, and lead here.

  `/history/<number>` shows one; `?at=<seq>` scrolls to a message, which
  is where a search hit and a reply's quote lead. A conversation page
  reads a window of at most 200 messages by `seq`
  (`Joseph.History.window/2`), with buttons that load the ones before and
  after it, and holds 400 at most: past that, the messages at the far end
  leave the page (the stream's `limit`) and its button brings them back.
  The conversation in use can be read too, and its page follows it as
  messages arrive: it subscribes before it reads anything, reads up to the
  event it read last, and takes the events after that from the
  subscription, so none is missed or drawn twice. Its header counts those
  events itself, and follows how it ended and whether a later
  conversation has begun; an ended conversation's page stops following
  once the later one has begun.

  A page that connects again reads from the first message it had
  (`JosephWeb.Place`), as many as it holds at most, so a reader who went
  back stays where they are, and a reader who was at the end of the
  conversation is at its end again.
  """

  use JosephWeb, :live_view

  import JosephWeb.ConversationComponents, only: [bubble: 1, marker: 1, message: 2]

  import JosephWeb.HistoryComponent,
    only: [ended: 1, messages_label: 1, compactions_label: 1]

  alias Joseph.History
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias JosephWeb.Place

  # The most messages a conversation page reads at once, the most on
  # either side of the one `?at=` names, and the most it holds: past that,
  # the messages furthest from the ones just added leave the page, and the
  # Earlier or Later button brings them back.
  @window 200
  @around 100
  @max_items 400

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "History")
     |> assign(:conversation, nil)
     # The place the page had when it lost its connection, for its first
     # reading of the conversation, or nil.
     |> assign(:place, Place.read(socket, :history))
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
         |> push_navigate(to: JosephWeb.HistoryComponent.path(%{}))}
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
      case {kept(socket.assigns.place, conversation, through), Integer.parse(to_string(at))} do
        {%{} = window, _at} ->
          {window.events, window.reactions, window.earlier, window.later}

        {nil, {seq, ""}} ->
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
      |> assign(:place, nil)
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

  # What a page that connects again reads: from the first message it had,
  # in this conversation, as many as it holds at most. A page whose
  # reader was at the end of the conversation reads the last of them, so
  # that it is at the end again and follows it, and the oldest have left
  # as they do when messages arrive. Any other reads the first, and what
  # lies after those is a button away: the browser says "end" only for a
  # reader who is there. Nil for a page with no place, and for a place
  # that is in another conversation or holds no message.
  defp kept({id, first, at_end?}, %{id: id}, through) do
    last = if at_end?, do: [before: through + 1], else: []

    window =
      History.window(id, [after: first - 1, limit: @max_items, through: through] ++ last)

    if window.events != [], do: window
  end

  defp kept(_place, _conversation, _through), do: nil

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

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:history}>
      <div class="mx-auto max-w-3xl space-y-4">
        <div id="history-conversation" class="glass glass-card p-4 sm:p-5">
          <div class="flex flex-wrap items-center gap-2">
            <%!-- Opens the history overlay over this page, where the
            other conversations and the search are. --%>
            <button
              type="button"
              id="history-back"
              aria-haspopup="dialog"
              phx-click={JS.push("open", target: "#history-menu")}
              class="glass-btn glass-btn-quiet glass-btn-icon"
              aria-label="All conversations"
              title="All conversations"
            >
              <.icon name="hero-queue-list" class="size-5" />
            </button>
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
          data-place={Place.attr(@socket, :history, @conversation.id, @first_seq, not @later?)}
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
end
