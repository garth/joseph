defmodule JosephWeb.NeedsComponents do
  @moduledoc """
  The "Needs you" group at the top of the dashboard's task list
  (`Joseph.Needs`): what the page keeps for it, and how it is drawn.

  The page keeps the rows (`:needs`), how many are open (`:needs_count`),
  which rows are unfolded (`:needs_open`) and whether the group is folded
  (`:needs_collapsed`). `:needs_open` is `:auto` while the group is empty.
  When its first rows come, the newest is unfolded if there are three at
  most, and that choice stays: a row that comes later is folded, and never
  folds the one being read. An answered question leaves at once, on the
  page that answered it as on every other: the conversation keeps the
  question with its answer.

  The rows in Later (`:needs_later`, soonest first, those with no date
  last) are kept apart: they are under a line of their own, folded until
  the reader unfolds it (`:needs_later_open`), and are not in the count.

  More than two pull requests share one row (`p-all`, of kind
  `:pull_requests`), which unfolds to a line for each. The count still has
  each of them.

  An unfolded row has what is needed to deal with it there: what to read,
  the buttons, and a box to type a reply in. `JosephWeb.NeedsActions` sends
  what is pressed and typed. Every button and box carries the decision
  reference of the row it was drawn from (`Joseph.Needs.Decision`), and
  the button for several pull requests those of each it lists, so that
  nothing is sent about a row that has changed.

  What takes a query to show, such as a task's last words, is read for the
  unfolded rows only (`:needs_details`), and `:needs_notes` has what came
  of the last press in each row. A prompt in a terminal is the one thing
  that is answered elsewhere: its row says so, and its button goes to the
  terminal, which takes the focus.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  import JosephWeb.JosephComponents,
    only: [
      action: 1,
      attention_label: 1,
      clock: 1,
      elapsed: 1,
      pr_link: 1,
      unconfirmed_message: 1,
      waiting_message: 1
    ]

  import JosephWeb.ReactionComponents, only: [reaction_options: 1]

  alias Joseph.Needs
  alias Joseph.Sessions
  alias JosephWeb.Attention
  alias Phoenix.LiveView.JS

  # What only the user's own hands can put right: a prompt in a terminal,
  # and a message that is held. A reply would wait behind either.
  @by_hand ~w(blocked message_unconfirmed message_waiting)

  # Where a row in Later with no date is sorted: after those with one.
  @no_date ~U[9999-12-31 23:59:59Z]

  @doc "The page's assigns for the group, with the rows as they stand."
  def init(socket) do
    socket
    |> assign(needs_open: :auto, needs_collapsed: false)
    |> assign(needs_later_open: false, needs_notes: %{}, needs_details: %{}, needs_forms: nil)
    |> load(false)
  end

  @doc """
  Reads the rows again. `motion` says whether the change is a live one,
  whose rows come and go as the task list's do.
  """
  def load(socket, motion \\ true) do
    open = Needs.list()
    {later, now} = Enum.split_with(open, & &1.later)

    socket
    |> assign(:needs, now |> shared() |> Enum.sort_by(& &1.at, {:desc, DateTime}))
    |> assign(:needs_later, Enum.sort_by(later, &(&1.later.until || @no_date), DateTime))
    |> assign(:needs_count, length(now))
    |> assign(:needs_motion, motion)
    |> unfold()
    |> detail()
    |> tell_forms()
  end

  # The boxes that the rows of the page have, folded or not.
  defp forms(rows), do: for(row <- rows, answerable?(row), do: form_id(row.id))

  # A row that leaves takes its box along, so the page is told which boxes
  # there are as they change, and as it connects. It puts what was typed in
  # any other into the message box (assets/js/row_reply.js).
  defp tell_forms(%{assigns: assigns} = socket) do
    forms = forms(assigns.needs ++ assigns.needs_later)

    if Phoenix.LiveView.connected?(socket) and forms != assigns.needs_forms do
      socket
      |> assign(:needs_forms, forms)
      |> Phoenix.LiveView.push_event("needs:forms", %{forms: forms})
    else
      socket
    end
  end

  # Reads what the unfolded rows show besides the rows themselves, and
  # forgets what was said of rows that have gone.
  defp detail(%{assigns: assigns} = socket) do
    rows = assigns.needs ++ assigns.needs_later
    open = opened(assigns)
    ids = Enum.flat_map(rows, &[&1.id | Enum.map(&1[:rows] || [], fn line -> line.id end)])

    socket
    |> assign(
      :needs_details,
      for(row <- rows, row.id in open, into: %{}, do: {row.id, details(row)})
    )
    |> assign(:needs_notes, Map.take(assigns.needs_notes, ids))
  end

  defp details(%{kind: :task, chain: nil, task: task}) do
    case task.attention do
      "message_unconfirmed" -> %{unconfirmed: Sessions.unconfirmed_input(task.id)}
      "message_waiting" -> %{waiting: Sessions.waiting_message(task)}
      calm when calm in [nil, "waiting", "awaiting_peer"] -> %{}
      _look -> %{message: Attention.message(task), note: last_note(task)}
    end
  end

  defp details(%{kind: kind} = row) when kind in [:pull_request, :pull_requests],
    do: %{reports: Sessions.outcomes(for pull <- row[:rows] || [row], do: pull.task.id)}

  defp details(_row), do: %{}

  defp last_note(task) do
    with %{payload: payload} <- Sessions.latest_progress([task.id])[task.id],
         do: payload["message"]
  end

  @doc "The row `id` of the page, or the line of a shared row, or `nil`."
  def find(%{assigns: %{needs: rows, needs_later: later}}, id) do
    (rows ++ later)
    |> Enum.flat_map(&[&1 | &1[:rows] || []])
    |> Enum.find(&(&1.id == id))
  end

  @doc "Whether a reply can be typed in `row`."
  def answerable?(%{kind: :task, chain: nil, task: task}), do: task.attention not in @by_hand
  def answerable?(_row), do: true

  @doc """
  The DOM ID of the box in the row `id`. It is the row's for good. What
  the row asks can change under it, and the words in it keep the decision
  they were begun on (assets/js/row_reply.js).
  """
  def form_id(id), do: "need-#{id}-form"

  @doc "The pull requests of a shared row that passed their checks."
  def passed(%{rows: rows}), do: Enum.filter(rows, &(&1.state == "passed"))

  @doc """
  What `row` is about, for the line above the words that move to the
  message box when it leaves (`Joseph.Needs.about/1`).
  """
  def about(%{rows: rows}), do: Enum.map_join(rows, ", ", &Needs.about/1)
  def about(row), do: Needs.about(row)

  @doc "The first characters of a commit's hash, as GitHub shows it."
  def short(hash), do: String.slice(hash, 0, 7)

  # The reference of a decision about each of `rows`.
  defp decision(rows), do: rows |> Enum.map(& &1.decision) |> Enum.sort() |> Enum.join(" ")

  defp pull_name(pull), do: "#{pull.repo} ##{pull.number}"

  # The confirmation lists what exactly will be asked for.
  defp each(rows), do: Enum.map_join(rows, "\n", &"#{pull_name(&1)} at #{short(&1.head)}")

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
          decision: decision(pulls),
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
    assign(socket, :needs_open, MapSet.new(Enum.take(rows, 1), & &1.id))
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
    |> update(:needs_notes, &Map.delete(&1, id))
    |> detail()
  end

  @doc "Folds the group, or unfolds it."
  def collapse(socket), do: update(socket, :needs_collapsed, &(not &1))

  @doc """
  What the page reads out when message `seq` of `session_id` was answered
  from the list, since its row goes: the question's title and the answer.
  """
  def answered(session_id, seq) do
    case Needs.get(session_id, seq) do
      %{title: title, settled: %{answer: answer}} when is_binary(answer) ->
        "Answered “#{title || "Untitled question"}”: #{answer}"

      _ ->
        "Answered."
    end
  end

  @doc """
  The reader says that what the row `id` in Later waits for has come
  about (its Now button). The row goes back into the list. Returns `{:ok,
  title, socket}`, with the row's title for what the page reads out, or
  `:error` for a row that was not waiting.
  """
  def now(socket, id) do
    with %{title: title} <- Enum.find(socket.assigns.needs_later, &(&1.id == id)),
         :ok <- Needs.now(id) do
      {:ok, title, load(socket)}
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
  When the row that has the keyboard's focus leaves, the focus goes to the
  row after it, or the one before, or to what `data-keep-focus` names.
  For a second after rows come or go, a tap on an answer is not sent, as
  another question may have moved under the finger, and the page says so
  (`data-guard-taps`, `assets/js/tap_guard.js`).

  A row's heading is a button that unfolds it. Unfolded, a question shows
  the whole message and its buttons, which send `react` as the message's
  own do, a box for a reply in words and links to the message and to the
  page's own message box; a task shows what it asked or what is wrong with
  it, with a box that answers the task; a pull request has a button that
  asks Joseph to have it merged or mended.

  `cards` are the decisions that wait in the cards above the lists: the
  permission requests, and a message of the user's to Joseph that is held.
  On a phone the cards lie behind the sheet with this list, so each has a
  line at the top that goes to it.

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
  attr :details, :map, default: %{}
  attr :notes, :map, default: %{}
  attr :cards, :list, default: []

  def needs_group(assigns) do
    assigns = assign(assigns, :unfolded, opened(%{needs_open: assigns.open}))

    ~H"""
    <%!-- Looks after what is typed in a row when the row or the connection
    goes (assets/js/row_reply.js). --%>
    <div id="needs-drafts" phx-hook="RowDrafts" hidden></div>
    <div
      id="needs"
      phx-hook="TaskMotion"
      data-motion={if(@motion, do: "on", else: "off")}
      data-keep-focus="tasks-heading tasks-search-input"
      data-guard-taps
      class={[
        "space-y-2",
        @rows == [] && @later == [] && "lg:!mb-0",
        @rows == [] && @later == [] && @cards == [] && "!mb-0"
      ]}
    >
      <button
        :for={card <- @cards}
        type="button"
        id={"need-card-#{card.to}"}
        phx-click={JS.dispatch("joseph:task-filtered", detail: %{to: card.to})}
        class="glass glass-card glass-warm flex min-h-11 w-full cursor-pointer items-center gap-2.5 px-3 py-2 text-left focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary lg:hidden"
      >
        <.icon name="hero-shield-exclamation" class="size-5 shrink-0 text-warning" />
        <span class="min-w-0 flex-1">
          <span class="line-clamp-2 text-sm font-semibold break-words text-ink">{card.title}</span>
          <span class="text-xs text-ink-muted">{card.why}</span>
        </span>
        <.icon name="hero-arrow-right-mini" class="size-4 shrink-0 text-ink-muted" />
      </button>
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
        details={@details[row.id] || %{}}
        notes={@notes}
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
        details={@details[row.id] || %{}}
        notes={@notes}
      />
    </div>
    """
  end

  # The rows a heading's button unfolds, for its `aria-controls`.
  defp ids(rows), do: Enum.map_join(rows, " ", &("need-" <> &1.id))

  attr :row, :map, required: true
  attr :open?, :boolean, required: true
  attr :details, :map, required: true
  attr :notes, :map, required: true

  defp need(%{row: row} = assigns) do
    assigns =
      assign(assigns,
        id: "need-" <> row.id,
        pulls: row[:rows] || if(row.kind == :pull_request, do: [row], else: [])
      )

    ~H"""
    <div
      id={@id}
      data-need={@row.kind}
      data-state={if(@open?, do: "open", else: "closed")}
      class="glass glass-card"
    >
      <div class="flex items-center">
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
      <div :if={@open?} id={"#{@id}-body"} class="px-3 pb-3">
        <div :if={@row.text} id={"#{@id}-text"} class="markdown break-words text-sm">
          {JosephWeb.Markdown.to_html(@row.text)}
        </div>
        <.trouble :if={@row.kind == :task} id={@id} row={@row} details={@details} />
        <%!-- A pull request's row, or each of those that share one. It
        leaves when GitHub says the pull request is merged or closed. --%>
        <ul :if={@pulls != []} id={"#{@id}-pulls"} class="space-y-3 text-sm">
          <.pull
            :for={pull <- @pulls}
            pull={pull}
            shared?={@row.kind == :pull_requests}
            report={@details[:reports][pull.task.id]}
            note={@row.kind == :pull_requests && @notes[pull.id]}
          />
        </ul>
        <.ask
          :if={@row.kind == :pull_requests and length(passed(@row)) > 1}
          id={"#{@id}-merge"}
          row={@row}
          asks="merge"
          decision={decision(passed(@row))}
          class="mt-3"
          data-confirm-detail={each(passed(@row))}
          data-confirm={"Ask Joseph to merge the #{length(passed(@row))} pull requests that passed their checks?"}
          data-confirm-action="Merge them"
        >
          Merge the {length(passed(@row))} that passed
        </.ask>
        <.reaction_options
          :if={@row.kind == :question}
          id={"#{@id}-reactions"}
          message={@row.seq}
          session={@row.session_id}
          options={@row.options}
          decision={@row.decision}
          labelled
        />
        <.before
          :if={@pulls == [] and (@row.kind == :question or @row.chain == nil)}
          id={@id}
          row={@row}
          class="mt-2"
        />
        <.reply_form :if={answerable?(@row)} row={@row} />
        <%!-- Read out by the page's status line, which stays when the row
        goes. --%>
        <p
          :if={@notes[@row.id]}
          id={"#{@id}-note"}
          class={[
            "mt-2 text-xs break-words",
            if(elem(@notes[@row.id], 0) == :error,
              do: "font-medium text-error",
              else: "text-ink-muted"
            )
          ]}
        >
          {elem(@notes[@row.id], 1)}
        </p>
        <div class="mt-2.5 flex flex-wrap items-center gap-x-3 gap-y-1 border-t border-[color:var(--glass-line)] pt-2 text-xs text-ink-muted">
          <p id={"#{@id}-asked"} class="min-w-0 flex-[1_1_100%] break-words">
            {if @row.kind == :question, do: "Asked by Joseph at", else: "Waiting since"}
            <.clock id={"#{@id}-at"} at={@row.at} /><span :if={@row[:tasks] not in [nil, []]}>, for {named(
              @row.tasks
            )}</span>
          </p>
          <.need_links id={@id} row={@row} />
        </div>
      </div>
    </div>
    """
  end

  defp named([task]), do: "the task #{task.name || "Untitled task"}"

  defp named(tasks) do
    {last, first} = tasks |> Enum.map(&(&1.name || "Untitled task")) |> List.pop_at(-1)
    "the tasks #{Enum.join(first, ", ")} and #{last}"
  end

  # What is wrong with a task, in the words of its page, with what there is
  # to read and to press.
  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :details, :map, required: true

  defp trouble(%{row: %{chain: %{}}} = assigns) do
    ~H"""
    <div id={"#{@id}-trouble"} class="space-y-2 text-sm">
      <p class="break-words">
        These tasks message each other about {@row.chain.purpose || "their work"}. The exchange is
        paused because {limit(@row.chain.reason)}.
        <span :if={@row.chain.held > 0}>
          {if @row.chain.held == 1,
            do: "One message waits.",
            else: "#{@row.chain.held} messages wait."}
        </span>
        Joseph has been told, and you can decide first.
      </p>
      <.before id={@id} row={@row} />
      <div class="flex flex-wrap gap-2">
        <.ask id={"#{@id}-resume"} row={@row} asks="resume">Let them carry on</.ask>
        <.ask id={"#{@id}-end"} row={@row} asks="end">End the exchange</.ask>
      </div>
      <p class="flex flex-wrap gap-x-3 text-xs">
        <.link
          :for={{task, n} <- Enum.with_index(@row.chain.tasks)}
          id={"#{@id}-chain-task-#{n}"}
          navigate={"/sessions/#{task.id}"}
          class={link_class()}
        >
          Open {task.name || "Untitled task"}
          <.icon name="hero-chevron-right-micro" class="size-3.5" />
        </.link>
      </p>
    </div>
    """
  end

  # The task is well, and waits for an answer.
  defp trouble(%{row: %{task: %{attention: attention}}} = assigns)
       when attention in [nil, "waiting", "awaiting_peer"],
       do: ~H""

  defp trouble(assigns) do
    ~H"""
    <div id={"#{@id}-trouble"} class={["space-y-2 text-sm", @row.text && "mt-3"]}>
      <.unconfirmed_message
        :if={@details[:unconfirmed]}
        input={elem(@details.unconfirmed, 0)}
        hold={elem(@details.unconfirmed, 1)}
        terminal?
        bare
        focus={"##{@id}-toggle"}
      />
      <.waiting_message
        :if={@details[:waiting]}
        session={@row.task}
        waiting={@details.waiting}
        terminal?
        bare
        focus={"##{@id}-toggle"}
      />
      <p :if={!@details[:unconfirmed] and !@details[:waiting]} class="break-words">
        {Attention.advice(@row.task.attention) || "The task needs a look."}
      </p>
      <pre
        :if={@details[:message]}
        id={"#{@id}-message"}
        tabindex="0"
        role="group"
        aria-label={
          if @row.task.attention == "blocked", do: "The end of its screen", else: "What it said last"
        }
        class="max-h-64 overflow-auto whitespace-pre-wrap break-words rounded-xl bg-well p-2.5 text-xs text-ink inset-shadow-xs"
      >{@details.message}</pre>
      <p :if={@details[:note] && !@details[:message]} id={"#{@id}-last-note"} class="break-words">
        Its last note: {@details.note}
      </p>
      <.ask
        :if={Needs.allowed?(@row, "carry_on")}
        id={"#{@id}-carry-on"}
        row={@row}
        asks="carry_on"
      >
        Ask it to carry on
      </.ask>
      <.link
        :if={@row.task.attention in ["blocked", "stalled"]}
        id={"#{@id}-terminal"}
        navigate={"/sessions/#{@row.task.id}#terminal-#{@row.task.id}"}
        class={["glass-btn", @row.task.attention == "blocked" && "glass-btn-primary"]}
      >
        <.icon name="hero-command-line-mini" class="size-4" /> Go to its terminal
      </.link>
    </div>
    """
  end

  defp limit("chain_hops"), do: "it reached the limit on replies in one exchange"
  defp limit("chain_messages_per_hour"), do: "it reached the limit on messages in an hour"
  defp limit("identical_messages"), do: "the same message was sent again and again"
  defp limit("chain_wall_time"), do: "it reached the limit on time"
  defp limit(_reason), do: "it reached a limit"

  # What the user decided about this before: something that was asked for
  # and is not done, or something that never arrived, with the words they
  # typed so that they can send them again.
  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :class, :any, default: nil

  defp before(assigns) do
    ~H"""
    <p
      :if={@row.requested && @row.requested.lost == nil}
      id={"#{@id}-sent-before"}
      class={[@class, "text-xs text-ink-muted"]}
    >
      {asked_for(@row.requested.action)} at
      <.clock
        id={"#{@id}-requested"}
        at={@row.requested.at}
      />, and it is still {still(@row)}.
    </p>
    <div :if={@row.unsent} id={"#{@id}-unsent"} class={[@class, "text-xs text-ink-muted"]}>
      <p>
        What you sent at <.clock id={"#{@id}-unsent-at"} at={@row.unsent.at} />
        {if @row.unsent.outdated,
          do: "was not passed on, because the task had asked this by then.",
          else: "was not delivered, so nothing came of it."}
      </p>
      <p
        :if={@row.unsent.text}
        id={"#{@id}-unsent-text"}
        class="mt-1 whitespace-pre-wrap break-words border-l-2 border-[color:var(--glass-line)] pl-2 text-ink"
        phx-no-format
      >{@row.unsent.text}</p>
    </div>
    """
  end

  defp asked_for("merge"), do: "You asked Joseph to merge it"
  defp asked_for("fix"), do: "You asked Joseph to have it fixed"
  defp asked_for("resume"), do: "You asked Joseph to let them carry on"
  defp asked_for("end"), do: "You asked Joseph to end it"
  defp asked_for(action) when action in ["reply", "carry_on"], do: "You sent the task a message"
  defp asked_for(_remark), do: "You wrote to Joseph about it"

  defp still(%{kind: :pull_request}), do: "open"
  defp still(%{chain: %{}}), do: "paused"
  defp still(_row), do: "waiting"

  # One pull request: its link, what GitHub says of it, what the task
  # reported, and the button for what comes next.
  attr :pull, :map, required: true
  attr :shared?, :boolean, required: true
  attr :report, :any, required: true
  attr :note, :any, required: true

  defp pull(assigns) do
    assigns = assign(assigns, :id, "need-#{assigns.pull.id}")

    ~H"""
    <li id={"#{@id}-pull"} class="flex flex-wrap items-center gap-x-2 gap-y-1">
      <span :if={@shared?} class="basis-full font-medium break-words">
        {@pull.title || "Untitled task"}
      </span>
      <.pr_link
        id={"#{@id}-link"}
        url={@pull.url}
        label={pull_name(@pull)}
        class="pointer-coarse:min-h-11"
      />
      <span id={"#{@id}-head"} class="text-xs text-ink-muted" title={@pull.head}>
        at <span class="font-mono">{short(@pull.head)}</span>, {checks(@pull.state)}
      </span>
      <.ask
        :if={Needs.allowed?(@pull, "merge")}
        id={"#{@id}-merge"}
        row={@pull}
        asks="merge"
        class="ml-auto"
        aria-label={"Merge it: #{pull_name(@pull)} at #{short(@pull.head)}, #{@pull.title}"}
      >
        Merge it
      </.ask>
      <.ask
        :if={Needs.allowed?(@pull, "fix")}
        id={"#{@id}-fix"}
        row={@pull}
        asks="fix"
        class="ml-auto"
        aria-label={"Have it fixed: #{pull_name(@pull)}, #{@pull.title}"}
      >
        Have it fixed
      </.ask>
      <.before id={@id} row={@pull} class="basis-full" />
      <p
        :if={@note}
        id={"#{@id}-line-note"}
        class={["basis-full text-xs", elem(@note, 0) == :error && "font-medium text-error"]}
      >
        {elem(@note, 1)}
      </p>
      <%!-- The browser keeps whether the reader has unfolded it. --%>
      <details
        :if={@report}
        id={"#{@id}-report"}
        open={!@shared?}
        phx-mounted={JS.ignore_attributes("open")}
        class="group/report max-w-full open:basis-full"
      >
        <summary class="flex min-h-8 cursor-pointer list-none items-center gap-1 text-xs font-semibold text-ink-muted focus-visible:outline-2 focus-visible:outline-primary pointer-coarse:min-h-11">
          <.icon
            name="hero-chevron-right-micro"
            class="size-3.5 transition-transform group-open/report:rotate-90"
          /> What the task reported
        </summary>
        <div
          id={"#{@id}-report-text"}
          tabindex="0"
          role="group"
          aria-label="What the task reported"
          class="markdown max-h-64 overflow-auto break-words rounded-xl bg-well p-2.5 text-sm"
        >
          {JosephWeb.Markdown.to_html(@report)}
        </div>
      </details>
      <.link
        :if={@shared?}
        id={"#{@id}-task"}
        navigate={"/sessions/#{@pull.task.id}"}
        class={[link_class(), "ml-auto text-xs"]}
      >
        Open task <.icon name="hero-chevron-right-micro" class="size-3.5" />
      </.link>
    </li>
    """
  end

  # A button that asks for something in the user's name. It submits the
  # decision it was drawn for, which the server compares with the row as it
  # stands. `data-need-send` has the list hold back a tap just after the
  # rows moved or the button changed.
  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :asks, :string, required: true
  attr :decision, :string, default: nil, doc: "for a part of what the row is about"
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  defp ask(assigns) do
    ~H"""
    <.action
      type="button"
      id={@id}
      phx-click="need_action"
      phx-value-need={@row.id}
      phx-value-do={@asks}
      phx-value-decision={@decision || @row.decision}
      data-need-send
      class={["min-h-8 px-3 text-xs pointer-coarse:min-h-11", @class]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </.action>
    """
  end

  # The box for a reply in words. The hook keeps what is typed, so nothing
  # the server draws again takes it away. It keeps the decision that the
  # words were begun on too, from `data-decision`, and submits that one.
  attr :row, :map, required: true

  defp reply_form(assigns) do
    assigns = assign(assigns, id: form_id(assigns.row.id), label: reply_label(assigns.row))

    ~H"""
    <form
      id={@id}
      phx-hook="RowReply"
      phx-submit="need_reply"
      data-decision={@row.decision}
      data-about={about(@row)}
      class="mt-3 flex items-end gap-2"
    >
      <input type="hidden" name="need" value={@row.id} />
      <div id={"#{@id}-box"} phx-update="ignore" class="min-w-0 flex-1">
        <input type="hidden" name="key" data-message-key />
        <input type="hidden" name="decision" data-message-decision />
        <label for={"#{@id}-body"} class="sr-only">{@label}</label>
        <textarea
          id={"#{@id}-body"}
          name="body"
          rows="1"
          placeholder={@label}
          autocomplete="off"
          class="glass-input max-h-40 resize-none pointer-coarse:text-base"
        ></textarea>
      </div>
      <button
        type="submit"
        id={"#{@id}-send"}
        data-need-send
        aria-label={"Send: #{@label}"}
        class="glass-btn glass-btn-icon shrink-0"
      >
        <.icon name="hero-paper-airplane-mini" class="size-4" />
      </button>
    </form>
    """
  end

  defp reply_label(%{kind: :question}), do: "Reply in your own words"
  defp reply_label(%{kind: :task, chain: nil, asked: nil}), do: "Message the task"
  defp reply_label(%{kind: :task, chain: nil}), do: "Answer the task"
  defp reply_label(_row), do: "Tell Joseph something else"

  # The title and the line under it: the project, why the row is there and
  # how long it has waited.
  attr :id, :string, required: true
  attr :row, :map, required: true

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
          <span :if={!@row.later || why(@row)} aria-hidden="true">·</span>
        </span>
        <span :if={why(@row)}>{why(@row)}</span>
        <span :if={!@row.later and why(@row)} aria-hidden="true">·</span>
        <span
          :if={@row.later}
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
        <span :if={!@row.later}>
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
      <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" /> Use the message box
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
  defp need_links(%{row: %{chain: %{}}} = assigns), do: ~H""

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
  defp why(%{kind: :task, chain: %{}}), do: "their messages are paused"

  # What is wrong with a task comes before the fact that it also waits.
  defp why(%{kind: :task, task: task, waits: waits}) do
    attention_label(task.attention) ||
      if(waits, do: "waits for your answer", else: "needs a look")
  end

  # A draft, and one whose checks run, says so in what it waits for.
  defp why(%{kind: :pull_request, later: %{github: words}} = row) when is_binary(words),
    do: pull_name(row)

  defp why(%{kind: :pull_request} = row), do: "#{pull_name(row)}, #{checks(row.state)}"

  defp why(%{kind: :pull_requests, rows: rows}) do
    case rows |> Enum.frequencies_by(& &1.state) |> Enum.sort_by(&elem(&1, 1), :desc) do
      [{state, _count}] -> checks(state)
      several -> Enum.map_join(several, ", ", fn {state, count} -> "#{count} #{share(state)}" end)
    end
  end

  @doc "What GitHub last said of a pull request (`state` of its row), in words."
  def checks("passed"), do: "checks passed"
  def checks("failed"), do: "checks failed"
  def checks("pending"), do: "checks running"
  def checks("draft"), do: "draft"
  def checks(_open), do: "no checks"

  # The same after a number, for a row that several share.
  defp share(state) when state in ["passed", "failed"], do: state
  defp share("pending"), do: "with checks running"
  defp share("draft"), do: "still a draft"
  defp share(_open), do: "without checks"
end
