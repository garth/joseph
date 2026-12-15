defmodule JosephWeb.HistoryComponent do
  @moduledoc """
  The history button in the header and the overlay it opens: every
  conversation with Joseph (`Joseph.History`), newest first, twenty to a
  page, with its number, its title, when it began and ended, how it ended
  and how many messages it holds, and a search of the messages of all of
  them, or of one, which a search that stopped short offers.

  The button and the overlay are `JosephWeb.OverlayComponents.overlay/1`,
  the same as the workspaces overlay's (`JosephWeb.WorkspacesComponent`):
  closed by the button, Esc, a click outside it or its close button, with
  the focus moved to its title and back. Below the `sm` width the phone's
  menu has a History item that opens it.

  Choosing a conversation, or a search hit, goes to the History reader
  (`JosephWeb.HistoryLive`, `/history/<number>`, with `?at=<seq>` for a
  hit), which loads the conversation a window at a time and follows the
  one in use. The page, the search and its scope live in the component
  while the overlay is open, and are read afresh each time it opens.

  `on_mount/4`, in the `:device` live_session, opens it when the address
  has `history=1`, with `history_q`, `history_in` and `history_page` for
  a search and a page, which is where the old list's address, `/history`,
  leads (`JosephWeb.RetiredPageController`).
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 2]

  alias Joseph.History

  @id "history-menu"
  @per_page 20
  # How many conversations a search that stopped short offers to search
  # one by one.
  @offered 5

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) and open_param?(params) do
      send_update(__MODULE__,
        id: @id,
        open: true,
        params: %{
          "q" => params["history_q"],
          "in" => params["history_in"],
          "page" => params["history_page"]
        }
      )
    end

    {:cont, socket}
  end

  defp open_param?(%{"history" => value}), do: value in ["1", "open", "true"]
  defp open_param?(_params), do: false

  @doc """
  The address that opens the overlay over the dashboard with a search and
  a page, as the old list's address (`/history?q=&in=&page=`) gave them.
  """
  def path(params) do
    query = params |> Map.get("q") |> to_string() |> String.trim()

    extra =
      [
        history_q: query != "" && query,
        history_in: query != "" && scope(params["in"]),
        history_page: query == "" && page_number(params["page"]) > 1 && params["page"]
      ]
      |> Enum.filter(fn {_key, value} -> value end)

    ~p"/?#{[history: 1] ++ extra}"
  end

  @impl true
  def mount(socket) do
    {:ok, socket |> assign(:open, false) |> reset()}
  end

  defp reset(socket) do
    assign(socket,
      query: "",
      scope: nil,
      missing_scope: nil,
      search_form: to_form(%{"q" => "", "in" => nil}, as: :search),
      page: 1,
      page_count: 1,
      total: 0,
      conversations: [],
      hits: [],
      more_hits?: false,
      complete?: true,
      stopped?: false,
      unsearched: [],
      misplaced: [],
      too_many_words?: false
    )
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :params]))

    socket =
      if assigns[:open] == true and not socket.assigns.open,
        do: open(socket, assigns[:params] || %{}),
        else: socket

    {:ok, socket}
  end

  @impl true
  # As with the workspaces button, the button sends "open" or "close" for
  # the state it was drawn in, never a toggle.
  def handle_event("open", _params, socket), do: {:noreply, open(socket, %{})}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("search", %{"search" => search}, socket) do
    {:noreply, if(socket.assigns.open, do: load(socket, search), else: socket)}
  end

  def handle_event("page", %{"page" => page}, socket) do
    {:noreply, if(socket.assigns.open, do: load(socket, %{"page" => page}), else: socket)}
  end

  def handle_event("scope", params, socket) do
    if socket.assigns.open do
      {:noreply, load(socket, %{"q" => socket.assigns.query, "in" => params["in"]})}
    else
      {:noreply, socket}
    end
  end

  defp open(socket, params), do: socket |> assign(:open, true) |> load(params)

  defp close(socket), do: socket |> assign(:open, false) |> reset()

  # Reads the list, or the search, that the parameters ask for.
  defp load(socket, params) do
    query = params["q"] |> to_string() |> String.trim() |> String.slice(0, 200)
    scope = scope(params["in"])

    socket =
      assign(socket,
        query: query,
        scope: scope,
        missing_scope: nil,
        search_form: to_form(%{"q" => query, "in" => scope}, as: :search)
      )

    if query == "",
      do: list(socket, page_number(params["page"])),
      else: search(socket, query, scope)
  end

  defp list(socket, page) do
    {conversations, total} = History.list(limit: @per_page, offset: (page - 1) * @per_page)
    page_count = max(div(total + @per_page - 1, @per_page), 1)

    # A page past the end shows the last.
    if page > page_count and total > 0 do
      list(socket, page_count)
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
        too_many_words?: false
      )
    end
  end

  defp search(socket, query, scope) do
    case History.search(query, limit: 50, conversation: scope, raw: true) do
      {:error, :not_found} ->
        socket
        |> assign(:search_form, to_form(%{"q" => query, "in" => nil}, as: :search))
        |> search(query, nil)
        |> assign(:missing_scope, scope)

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
                misplaced: [],
                too_many_words: true
              }
          end

        assign(socket,
          scope: scope,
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
          too_many_words?: found.too_many_words
        )
    end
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

  defp conversations_text([number]), do: "conversation #{number}"

  defp conversations_text(numbers) do
    {rest, [last]} = Enum.split(numbers, -1)
    "conversations #{Enum.join(rest, ", ")} and #{last}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself)}>
      <.overlay
        name="history"
        open={@open}
        target={@myself}
        title="History"
        icon="hero-chat-bubble-left-right"
        close_label="Close history"
        panel_class="history-panel"
      >
        <:summary>
          <%= if @query == "" do %>
            {conversations_label(@total)}
          <% else %>
            {hits_label(length(@hits), @more_hits?)}
          <% end %>
        </:summary>
        <:head>
          <.form
            for={@search_form}
            id="history-search"
            phx-submit="search"
            phx-change="search"
            phx-target={@myself}
            role="search"
            class="mt-3"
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
                class="glass-input h-10 w-full rounded-full pl-9 pr-4"
              />
            </div>
          </.form>
        </:head>

        <%= if @query != "" do %>
          <.hits {assigns} />
        <% else %>
          <.conversations {assigns} />
        <% end %>
      </.overlay>
    </div>
    """
  end

  defp hits(assigns) do
    ~H"""
    <section id="history-hits" aria-labelledby="history-hits-title" class="space-y-2">
      <h3 id="history-hits-title" class="sr-only">
        {hits_label(length(@hits), @more_hits?)}
      </h3>
      <p
        :if={@missing_scope}
        id="history-scope-missing"
        class="px-1 text-xs text-ink-muted"
      >
        There is no conversation {@missing_scope}, so every conversation was searched.
      </p>
      <p
        :if={@scope}
        id="history-scope"
        class="flex flex-wrap items-center gap-x-2 px-1 text-xs text-ink-muted"
      >
        <span>In conversation {@scope} alone.</span>
        <button
          type="button"
          id="history-scope-clear"
          phx-click={JS.push("scope", value: %{in: ""}, target: @myself)}
          class="text-primary underline"
        >
          Search them all
        </button>
      </p>
      <p
        :if={@too_many_words?}
        id="history-too-many-words"
        class="overlay-row glass-solid text-sm text-ink-muted"
      >
        A search takes at most {History.limits().max_words} words. Leave out the less telling ones.
      </p>
      <p
        :if={@hits == [] and not @too_many_words?}
        id="history-no-hits"
        class="overlay-row glass-solid text-sm text-ink-muted"
      >
        <%= if @complete? do %>
          No message holds every word of “{@query}”.
        <% else %>
          No message among the newest {History.limits().scan_events} events holds every word of “{@query}”. The search stopped there, so older messages were not searched.
        <% end %>
      </p>
      <ul :if={@hits != []} id="history-hit-list" class="space-y-2">
        <li :for={hit <- @hits} id={"hit-#{hit.conversation}-#{hit.seq}"}>
          <.link
            navigate={~p"/history/#{hit.conversation}?at=#{hit.seq}"}
            class="overlay-row glass-solid"
          >
            <p class="flex flex-wrap items-center gap-x-2 text-xs text-ink-muted">
              <span class="font-semibold text-ink">Conversation {hit.conversation}</span>
              <span>{if hit.from == "user", do: "You", else: "Joseph"}</span>
              <.clock id={"hit-#{hit.conversation}-#{hit.seq}-at"} at={hit.at} />
            </p>
            <p class="mt-1 break-words text-sm text-ink">
              <%= for {part, matched?} <- History.snippet(hit.text, hit.words) do %>
                <mark :if={matched?} class="rounded bg-primary/25 px-0.5 text-ink">{part}</mark>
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
            <button
              type="button"
              id={"history-search-in-#{number}"}
              phx-click={JS.push("scope", value: %{in: number}, target: @myself)}
              class="glass-btn min-h-10 text-xs"
            >
              Conversation {number}
            </button>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  defp conversations(assigns) do
    ~H"""
    <section id="history-list" aria-label="Conversations" class="space-y-2">
      <p id="history-intro" class="px-1 pb-1 text-xs text-ink-muted">
        Resetting the conversation starts a new one and keeps the old one here. Joseph can read
        them too.
      </p>
      <p :if={@total == 0} id="history-empty" class="overlay-row glass-solid text-sm text-ink-muted">
        There are no conversations yet.
      </p>
      <ul :if={@conversations != []} id="conversations" class="space-y-2">
        <li :for={c <- @conversations} id={"conversation-#{c.number}"}>
          <.link
            navigate={~p"/history/#{c.number}"}
            id={"conversation-#{c.number}-link"}
            class="overlay-row glass-solid group flex items-start gap-3"
          >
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
                <span aria-hidden="true">·</span>
                <span id={"conversation-#{c.number}-count"}>{messages_label(c.messages)}</span>
                <span :if={c.compactions > 0} aria-hidden="true">·</span>
                <span :if={c.compactions > 0}>{compactions_label(c.compactions)}</span>
              </p>
            </div>
            <.ended id={"conversation-#{c.number}-ended"} ended={c.ended} />
          </.link>
        </li>
      </ul>
      <nav
        :if={@page_count > 1}
        id="history-pager"
        aria-label="Pages of conversations"
        class="flex items-center justify-between gap-2 pt-1 text-xs text-ink-muted"
      >
        <.page_button
          id="history-newer"
          page={@page > 1 && @page - 1}
          label="Newer conversations"
          target={@myself}
        >
          <.icon name="hero-chevron-left-mini" class="size-4" /> Newer
        </.page_button>
        <p class="tabular-nums" aria-live="polite">Page {@page} of {@page_count}</p>
        <.page_button
          id="history-older"
          page={@page < @page_count && @page + 1}
          label="Older conversations"
          target={@myself}
        >
          Older <.icon name="hero-chevron-right-mini" class="size-4" />
        </.page_button>
      </nav>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :page, :any, required: true
  attr :label, :string, required: true
  attr :target, :any, required: true
  slot :inner_block, required: true

  # Always a button, so that the focus stays on it when it turns off at
  # the first or last page.
  defp page_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      aria-label={@label}
      title={@label}
      aria-disabled={!@page && "true"}
      phx-click={@page && JS.push("page", value: %{page: @page}, target: @target)}
      class={[
        "glass-btn min-h-10 gap-1 text-xs",
        !@page && "cursor-default opacity-45 hover:bg-fill active:scale-100"
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc "How a conversation ended, as a chip."
  attr :id, :string, required: true
  attr :ended, :string, required: true

  def ended(assigns) do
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

  @doc false
  def messages_label(1), do: "1 message"
  def messages_label(n), do: "#{n} messages"

  @doc false
  def compactions_label(1), do: "compacted once"
  def compactions_label(n), do: "compacted #{n} times"

  defp conversations_label(0), do: "No conversations yet"
  defp conversations_label(1), do: "1 conversation"
  defp conversations_label(n), do: "#{n} conversations"

  defp hits_label(0, _more?), do: "No messages found"
  defp hits_label(1, _more?), do: "1 message found"
  defp hits_label(n, true), do: "The latest #{n} messages found"
  defp hits_label(n, false), do: "#{n} messages found"
end
