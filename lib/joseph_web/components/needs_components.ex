defmodule JosephWeb.NeedsComponents do
  @moduledoc """
  The "Needs you" group at the top of the dashboard's task list
  (`Joseph.Needs`): what the page keeps for it, and how it is drawn.

  The page keeps the rows (`:needs`), how many are open (`:needs_count`),
  which rows are unfolded (`:needs_open`), whether the group is folded
  (`:needs_collapsed`) and the questions this page answered
  (`:needs_kept`). `:needs_open` is `:auto` while the group is empty. When
  its first rows come, the newest is unfolded if there are three at most,
  and that choice stays: a row that comes later is folded, and never
  folds the one being read. An answered question stays where it was,
  ticked, until the reader folds the group, closes the phone's tasks
  panel or goes elsewhere in the list, so that nothing moves under a
  finger. Every other page drops the row at once.

  The rows in Later (`:needs_later`, soonest first, those with no date
  last) are kept apart: they are under a line of their own, folded until
  the reader unfolds it (`:needs_later_open`), and are not in the count.

  More than two pull requests share one row (`p-all`, of kind
  `:pull_requests`), which unfolds to a line for each. The count still has
  each of them.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]
  import Phoenix.LiveView, only: [push_event: 3]

  import JosephWeb.JosephComponents,
    only: [attention_label: 1, clock: 1, elapsed: 1, pr_label: 1, pr_link: 1]

  import JosephWeb.ReactionComponents, only: [reaction_options: 1]

  alias Joseph.Needs
  alias Phoenix.LiveView.JS

  # Where a row in Later with no date is sorted: after those with one.
  @no_date ~U[9999-12-31 23:59:59Z]

  @doc "The page's assigns for the group, with the rows as they stand."
  def init(socket) do
    socket
    |> assign(needs_open: :auto, needs_kept: MapSet.new(), needs_collapsed: false)
    |> assign(:needs_later_open, false)
    |> load(false)
  end

  @doc """
  Reads the rows again. `motion` says whether the change is a live one,
  whose rows come and go as the task list's do.
  """
  def load(socket, motion \\ true) do
    open = Needs.list()
    listed = MapSet.new(open, &{&1[:session_id], &1[:seq]})

    kept =
      for {session, seq} = key <- socket.assigns.needs_kept,
          not MapSet.member?(listed, key),
          row = Needs.get(session, seq),
          row.settled != nil,
          do: row

    # An answered row stays where it was, in Later too.
    {later, now} = Enum.split_with(open ++ kept, & &1.later)

    socket
    |> assign(:needs, now |> shared() |> Enum.sort_by(& &1.at, {:desc, DateTime}))
    |> assign(:needs_later, Enum.sort_by(later, &(&1.later.until || @no_date), DateTime))
    |> assign(:needs_count, Enum.count(open, &(&1.later == nil)))
    |> assign(:needs_motion, motion)
    |> unfold()
  end

  # More than two pull requests are one row, as old as the oldest.
  defp shared(rows) do
    case Enum.split_with(rows, &(&1.kind == :pull_request)) do
      {[_, _, _ | _] = pulls, others} ->
        projects = pulls |> Enum.map(& &1.project) |> Enum.filter(& &1) |> Enum.uniq()

        row = %{
          id: "p-all",
          kind: :pull_requests,
          title: "#{length(pulls)} pull requests wait for a yes",
          project: if(projects != [], do: Enum.join(projects, ", ")),
          at: pulls |> Enum.map(& &1.at) |> Enum.min(DateTime),
          rows: pulls,
          text: nil,
          later: nil
        }

        [row | others]

      _ ->
        rows
    end
  end

  # Chooses the row that is unfolded without being asked, once, as the
  # group gets its first rows. An empty group chooses again next time.
  defp unfold(%{assigns: %{needs: []}} = socket), do: assign(socket, :needs_open, :auto)

  defp unfold(%{assigns: %{needs_open: :auto, needs: rows}} = socket) when length(rows) <= 3 do
    first = rows |> Enum.reject(& &1[:settled]) |> Enum.take(1) |> MapSet.new(& &1.id)
    assign(socket, :needs_open, first)
  end

  defp unfold(%{assigns: %{needs_open: :auto}} = socket),
    do: assign(socket, :needs_open, MapSet.new())

  defp unfold(socket), do: socket

  @doc "Unfolds the row `id`, or folds it."
  def toggle(socket, id) do
    open = opened(socket.assigns)

    assign(
      socket,
      :needs_open,
      if(MapSet.member?(open, id), do: MapSet.delete(open, id), else: MapSet.put(open, id))
    )
  end

  @doc "Folds the group, or unfolds it. Folding lets the answered rows go."
  def collapse(socket) do
    socket |> update(:needs_collapsed, &(not &1)) |> seen()
  end

  @doc "This page answered message `seq` of `session_id`: its row stays, ticked."
  def keep(socket, session_id, seq) do
    socket
    |> assign(:needs_open, opened(socket.assigns))
    |> update(:needs_kept, &MapSet.put(&1, {session_id, seq}))
  end

  @doc "The reader has left the list: the answered rows go."
  def seen(socket) do
    if MapSet.size(socket.assigns.needs_kept) == 0,
      do: socket,
      else: socket |> assign(:needs_kept, MapSet.new()) |> load()
  end

  @doc """
  Moves the keyboard's focus to the row of message `seq` of `session_id`,
  which this page has just answered from the list: the button that was
  pressed is disabled by then, and the focus would be lost with it.
  """
  def focus(socket, session_id, seq) do
    case Needs.get(session_id, seq) do
      %{id: id} -> push_event(socket, "needs:focus", %{id: "need-" <> id, part: "answer"})
      nil -> socket
    end
  end

  @doc """
  The reader says that what the row `id` in Later waits for has come
  about (its Now button). The row goes back into the list and takes the
  focus, which its button would lose by going. Returns `{:ok, title,
  socket}`, with the row's title for what the page reads out, or `:error`
  for a row that was not waiting.
  """
  def now(socket, id) do
    with %{title: title} <- Enum.find(socket.assigns.needs_later, &(&1.id == id)),
         :ok <- Needs.now(id) do
      # A folded group has no row to take the focus, so its heading does.
      row = if socket.assigns.needs_collapsed, do: "needs", else: "need-" <> id
      {:ok, title, socket |> load() |> push_event("needs:focus", %{id: row, part: "toggle"})}
    else
      _ -> :error
    end
  end

  defp opened(%{needs_open: :auto}), do: MapSet.new()
  defp opened(%{needs_open: open}), do: open

  @doc """
  The group: its heading with the number of open rows, then a row for each
  thing that waits. It is always on the page, empty when nothing waits, so
  that the first row can grow in and the last shrink away (`TaskMotion`).

  A row's heading is a button that unfolds it. Unfolded, a question shows
  the whole message and its buttons, which send `react` as the message's
  own do, with Reply and a link to the message; a task shows what it
  asked, with a link to its page.

  Under the rows is the Later line, with how many rows wait there and
  when the next one comes back or lapses. It unfolds to those rows, each
  with what brings it back in place of its age, and a Now button on a
  row whose condition only the reader can see.
  """
  attr :rows, :list, required: true
  attr :later, :list, default: []
  attr :later_open, :boolean, default: false
  attr :count, :integer, required: true
  attr :open, :any, required: true
  attr :collapsed, :boolean, required: true
  attr :motion, :boolean, required: true

  def needs_group(assigns) do
    assigns = assign(assigns, :unfolded, opened(%{needs_open: assigns.open}))

    ~H"""
    <div
      id="needs"
      phx-hook="TaskMotion"
      data-motion={if(@motion, do: "on", else: "off")}
      class={["space-y-2", @rows == [] && @later == [] && "!mb-0"]}
    >
      <h3
        :if={@rows != []}
        id="needs-heading"
        class="glass-strip p-0 normal-case tracking-normal text-[color:var(--glass-warning)]"
      >
        <button
          type="button"
          id="needs-toggle"
          phx-click="toggle_needs"
          aria-expanded={to_string(not @collapsed)}
          aria-controls={if(not @collapsed, do: ids(@rows))}
          class="flex min-h-9 w-full cursor-pointer items-center justify-between gap-2 rounded-[inherit] pr-3 pl-[0.8rem] text-left focus-visible:outline-2 focus-visible:outline-offset-[-2px] focus-visible:outline-primary"
        >
          <span>
            Needs you <span :if={@count > 0} class="tabular-nums" id="needs-count">{@count}</span>
          </span>
          <.icon
            name="hero-chevron-down-mini"
            class={"size-4 shrink-0 transition-transform " <> if(@collapsed, do: "-rotate-90", else: "")}
          />
        </button>
      </h3>
      <.need
        :for={row <- if(@collapsed, do: [], else: @rows)}
        row={row}
        open?={MapSet.member?(@unfolded, row.id)}
      />
      <h3
        :if={@later != []}
        id="needs-later-heading"
        class="glass-strip p-0 normal-case tracking-normal text-ink-muted"
      >
        <button
          type="button"
          id="needs-later-toggle"
          phx-click="toggle_later"
          aria-expanded={to_string(@later_open)}
          aria-controls={if(@later_open, do: ids(@later))}
          class="flex min-h-9 w-full cursor-pointer items-center justify-between gap-2 rounded-[inherit] pr-3 pl-[0.8rem] text-left focus-visible:outline-2 focus-visible:outline-offset-[-2px] focus-visible:outline-primary"
        >
          <span>
            Later <span class="tabular-nums" id="needs-later-count">{length(@later)}</span>
            <span :if={hd(@later).later.until} class="ml-2 font-normal">
              next: <.clock id="needs-later-next" at={hd(@later).later.until} />
            </span>
          </span>
          <.icon
            name="hero-chevron-down-mini"
            class={"size-4 shrink-0 transition-transform " <> if(@later_open, do: "", else: "-rotate-90")}
          />
        </button>
      </h3>
      <.need
        :for={row <- if(@later_open, do: @later, else: [])}
        row={row}
        open?={MapSet.member?(@unfolded, row.id)}
      />
    </div>
    """
  end

  # The rows a heading's button unfolds, for its `aria-controls`.
  defp ids(rows), do: Enum.map_join(rows, " ", &("need-" <> &1.id))

  attr :row, :map, required: true
  attr :open?, :boolean, required: true

  defp need(%{row: row} = assigns) do
    settled = row[:settled]

    assigns =
      assign(assigns,
        id: "need-" <> row.id,
        settled: settled,
        open?: assigns.open? and settled == nil,
        pulls: row[:rows] || if(row.kind == :pull_request, do: [row], else: []),
        chosen: settled && settled.chosen
      )

    ~H"""
    <div
      id={@id}
      data-need={@row.kind}
      data-state={
        cond do
          @settled -> "settled"
          @open? -> "open"
          true -> "closed"
        end
      }
      class="glass glass-card"
    >
      <%!-- A settled row has nothing to unfold: it says what the answer
      was, and goes when the reader leaves the list. It takes the focus
      from the button that answered it (`focus/3`). --%>
      <div
        :if={@settled}
        id={"#{@id}-answer"}
        role={!@chosen && "status"}
        tabindex="-1"
        class="flex items-start gap-2.5 rounded-2xl p-3 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
      >
        <.icon
          name="hero-check-mini"
          class="mt-0.5 size-5 shrink-0 text-[color:var(--glass-success)]"
        />
        <.summary id={@id} row={@row} settled={@settled} />
      </div>
      <div :if={!@settled} class="flex items-center">
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click="toggle_need"
          phx-value-id={@row.id}
          aria-expanded={to_string(@open?)}
          aria-controls={"#{@id}-body"}
          class="flex w-full cursor-pointer items-start gap-2.5 rounded-2xl p-3 text-left focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
        >
          <.icon
            name={
              case @row.kind do
                :question -> "hero-question-mark-circle"
                :task -> "hero-user"
                _pull_request -> "app-pull-request"
              end
            }
            class={"mt-0.5 size-5 shrink-0 " <> if(@row.later, do: "text-ink-muted", else: "text-[color:var(--glass-warning)]")}
          />
          <.summary id={@id} row={@row} />
          <.icon
            name="hero-chevron-right-mini"
            class={"mt-0.5 size-4 shrink-0 text-ink-muted transition-transform " <> if(@open?, do: "rotate-90", else: "")}
          />
        </button>
        <%!-- Only the reader knows when a condition in words has come about. --%>
        <button
          :if={@row.later && @row.later.words}
          type="button"
          id={"#{@id}-now"}
          phx-click="need_now"
          phx-value-id={@row.id}
          aria-label={"Now: bring back #{@row.title}"}
          class="glass-btn mr-3 min-h-8 shrink-0 px-3 text-xs pointer-coarse:min-h-11"
        >
          Now
        </button>
      </div>
      <div :if={@open? or @chosen} id={"#{@id}-body"} class="px-3 pb-3">
        <div :if={@open? and @row.text} id={"#{@id}-text"} class="markdown break-words text-sm">
          {JosephWeb.Markdown.to_html(@row.text)}
        </div>
        <p
          :if={@open? and !@row.text and @row.kind == :task}
          id={"#{@id}-text"}
          class="text-sm text-ink-muted"
        >
          The task asked nothing. Its page shows where it stands.
        </p>
        <%!-- A pull request's row, or each of those that share one. It
        leaves when GitHub says the pull request is merged or closed. --%>
        <ul :if={@open? and @pulls != []} id={"#{@id}-pulls"} class="space-y-2 text-sm">
          <li
            :for={pull <- @pulls}
            id={"need-#{pull.id}-pull"}
            class="flex flex-wrap items-center gap-x-2 gap-y-0.5"
          >
            <span :if={@row.kind == :pull_requests} class="basis-full font-medium break-words">
              {pull.title || "Untitled task"}
            </span>
            <.pr_link id={"need-#{pull.id}-link"} url={pull.url} />
            <span class="text-xs text-ink-muted">{checks(pull.state)}</span>
            <.link
              :if={@row.kind == :pull_requests}
              id={"need-#{pull.id}-task"}
              navigate={"/sessions/#{pull.task.id}"}
              class={[link_class(), "ml-auto text-xs"]}
            >
              Open task <.icon name="hero-chevron-right-micro" class="size-3.5" />
            </.link>
          </li>
        </ul>
        <.reaction_options
          :if={@row.kind == :question}
          id={"#{@id}-reactions"}
          message={@row.seq}
          session={@row.session_id}
          options={@row.options}
          chosen={@chosen}
          labelled
        />
        <div
          :if={@open?}
          class="mt-2.5 flex flex-wrap items-center gap-x-3 gap-y-1 border-t border-[color:var(--glass-line)] pt-2 text-xs text-ink-muted"
        >
          <p id={"#{@id}-asked"} class="min-w-0 flex-[1_1_100%] break-words">
            {if @row.kind == :question, do: "Asked by Joseph at", else: "Waiting since"}
            <.clock id={"#{@id}-at"} at={@row.at} /><span :if={@row.kind == :question and @row.task}>, for the task {@row.task.name ||
              "Untitled task"}</span>
          </p>
          <.need_links id={@id} row={@row} />
        </div>
      </div>
    </div>
    """
  end

  # The title and the line under it: the project, why the row is there or
  # what the answer was, and how long it has waited.
  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :settled, :map, default: nil

  defp summary(assigns) do
    ~H"""
    <span class="min-w-0 flex-1">
      <span id={"#{@id}-title"} class="line-clamp-2 text-sm font-semibold break-words text-ink">
        {@row.title || "Untitled task"}
      </span>
      <span class="mt-1 flex flex-wrap items-center gap-x-1.5 text-xs text-ink-muted">
        <span :if={@row.project} class="inline-flex min-w-0 items-center gap-1.5 font-medium">
          <.icon name="hero-folder-mini" class="size-3.5 shrink-0" />
          <span class="truncate">{@row.project}</span>
          <span :if={@settled || !@row.later || why(@row)} aria-hidden="true">·</span>
        </span>
        <span :if={@settled} id={"#{@id}-settled"} class="min-w-0 break-words">
          {settled_label(@settled)}
          <.clock id={"#{@id}-settled-at"} at={@settled.settled_at} />{if @settled.answer,
            do: ": " <> @settled.answer}
        </span>
        <span :if={!@settled and why(@row)}>{why(@row)}</span>
        <span :if={!@settled and !@row.later and why(@row)} aria-hidden="true">·</span>
        <span
          :if={!@settled and @row.later}
          id={"#{@id}-until"}
          class="flex min-w-0 basis-full items-start gap-1.5"
        >
          <.icon name="hero-clock-mini" class="mt-px size-3.5 shrink-0" />
          <span class="min-w-0 break-words">
            <%= if @row.later.default do %>
              optional: lapses
              <.clock id={"#{@id}-until-at"} at={@row.later.until} />, then {@row.later.default}
            <% else %>
              <span :if={awaited(@row.later) == ""} class="sr-only">comes back</span>
              {awaited(@row.later)}
              <span :if={awaited(@row.later) != "" and @row.later.until}>or</span>
              <.clock :if={@row.later.until} id={"#{@id}-until-at"} at={@row.later.until} />
            <% end %>
          </span>
        </span>
        <span :if={!@settled and !@row.later}>
          <span class="sr-only">waiting for</span>
          <.elapsed id={"#{@id}-age"} from={@row.at} />
        </span>
      </span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true

  defp need_links(%{row: %{kind: :question}} = assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-reply"}
      phx-click={
        JS.push("reply", value: %{seq: @row.seq, session: @row.session_id})
        |> JS.focus(to: "#message-body")
        |> JS.dispatch("joseph:task-filtered", detail: %{to: "message-body"})
      }
      class={link_class()}
    >
      <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" /> Reply
    </button>
    <a
      id={"#{@id}-show"}
      href={
        if(@row.conversation,
          do: "/history/#{@row.conversation}?at=#{@row.seq}",
          else: "#messages-#{@row.seq}"
        )
      }
      data-reply-to={!@row.conversation && "messages-#{@row.seq}"}
      data-reply-list={!@row.conversation && "messages"}
      phx-click={
        !@row.conversation &&
          JS.dispatch("joseph:task-filtered", detail: %{to: "messages-#{@row.seq}"})
      }
      class={[link_class(), "ml-auto"]}
    >
      Show in {if(@row.conversation, do: "history", else: "conversation")}
      <.icon name="hero-chevron-right-micro" class="size-3.5" />
    </a>
    """
  end

  defp need_links(%{row: %{kind: :pull_requests}} = assigns), do: ~H""

  defp need_links(assigns) do
    ~H"""
    <.link id={"#{@id}-task"} navigate={"/sessions/#{@row.task.id}"} class={[link_class(), "ml-auto"]}>
      Open task <.icon name="hero-chevron-right-micro" class="size-3.5" />
    </.link>
    """
  end

  defp link_class,
    do:
      "inline-flex min-h-8 cursor-pointer items-center gap-1 rounded-lg font-semibold text-primary " <>
        "hover:underline focus-visible:outline-2 focus-visible:outline-primary pointer-coarse:min-h-11"

  # What brings a row in Later back besides its date, each thing it
  # waits for, in words.
  defp awaited(later) do
    waits =
      Enum.filter(
        [
          later.words,
          later.github,
          later.pr && "the pull request of #{later.pr} is merged or closed",
          later.task && "the task #{later.task} finishes"
        ],
        & &1
      )

    if waits == [], do: "", else: "when " <> Enum.join(waits, " or ")
  end

  defp why(%{kind: :question, waits: true}), do: "a task waits for this"
  defp why(%{kind: :question}), do: nil
  # What is wrong with a task comes before the fact that it also waits.
  defp why(%{kind: :task, task: task, waits: waits}) do
    attention_label(task.attention) ||
      if(waits, do: "waits for your answer", else: "needs a look")
  end

  # A draft, and one whose checks run, says so in what it waits for.
  defp why(%{kind: :pull_request, later: %{github: words}} = row) when is_binary(words),
    do: pr_label(row.url)

  defp why(%{kind: :pull_request} = row), do: "#{pr_label(row.url)}, #{checks(row.state)}"

  defp why(%{kind: :pull_requests, rows: rows}) do
    case rows |> Enum.frequencies_by(&checks(&1.state)) |> Enum.sort_by(&elem(&1, 1), :desc) do
      [{words, _count}] -> words
      several -> Enum.map_join(several, ", ", fn {words, count} -> "#{count} #{words}" end)
    end
  end

  # What GitHub last said of a pull request, in the row's words.
  defp checks("passed"), do: "checks passed"
  defp checks("failed"), do: "checks failed"
  defp checks("pending"), do: "checks running"
  defp checks("draft"), do: "draft"
  defp checks(_open), do: "no checks"

  defp settled_label(%{settled_how: "answered"}), do: "answered at"
  defp settled_label(%{settled_how: "replied"}), do: "replied at"
  defp settled_label(%{settled_how: "withdrawn"}), do: "withdrawn at"
  defp settled_label(%{settled_how: "replaced"}), do: "asked again at"
  defp settled_label(_settled), do: "settled at"
end
