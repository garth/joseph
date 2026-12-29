defmodule JosephWeb.NeedsComponents do
  @moduledoc """
  The "Needs you" group at the top of the dashboard's task list
  (`Joseph.Needs`): what the page keeps for it, and how it is drawn.

  The page keeps the rows (`:needs`), how many are open (`:needs_count`),
  which rows are unfolded (`:needs_open`) and whether the group is folded
  (`:needs_collapsed`). `:needs_open` is `:auto` while the group is empty.
  When its first rows come, the newest is unfolded if there are three at
  most, and that choice stays: a row that comes later is folded, and never
  folds the one being read.

  Each row is answered in place, with its buttons or in its text box
  (`JosephWeb.NeedsActions`). A row whose answer is on its way or being
  acted on says what the answer was, offers nothing more, comes after the
  others and is not in the count. When it isn't known whether an answer
  arrived, the row is as it was, with a line that says so and the words in
  its box.

  The rows in Later (`:needs_later`, soonest first, those with no date
  last) are kept apart: they are under a line of their own, folded until
  the reader unfolds it (`:needs_later_open`), and are not in the count.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  import JosephWeb.JosephComponents,
    only: [
      action: 1,
      attention_label: 1,
      clock: 1,
      elapsed: 1,
      pr_label: 1,
      pr_link: 1,
      resolve: 1,
      waiting_message: 1
    ]

  import JosephWeb.ReactionComponents, only: [reaction_options: 1]

  alias Joseph.Needs
  alias Joseph.Sessions
  alias JosephWeb.Attention
  alias JosephWeb.NeedsActions
  alias Phoenix.LiveView.JS

  # Where a row in Later with no date is sorted: after those with one.
  @no_date ~U[9999-12-31 23:59:59Z]

  @doc "The page's assigns for the group, with the rows as they stand."
  def init(socket) do
    socket
    |> assign(needs_open: :auto, needs_collapsed: false)
    |> assign(needs_later_open: false, needs_boxes: %{})
    |> load(false)
  end

  @doc """
  Reads the rows again. `motion` says whether the change is a live one,
  whose rows come and go as the task list's do.
  """
  def load(socket, motion \\ true) do
    {later, now} = Needs.list() |> Enum.map(&detail/1) |> Enum.split_with(& &1.later)
    {answered, open} = Enum.split_with(now, &Needs.answered?/1)

    socket
    |> assign(:needs, open ++ answered)
    |> assign(:needs_later, Enum.sort_by(later, &(&1.later.until || @no_date), DateTime))
    |> assign(:needs_count, length(open))
    |> assign(:needs_motion, motion)
    |> unfold()
  end

  # What a row shows besides what the list says of it: the message it holds
  # because nobody knows whether it arrived (`:held`, with the number that
  # settles it), the message that cannot go in (`:waiting`), and what a task
  # that stopped said last (`:said`).
  defp detail(row) do
    held_in =
      cond do
        row.answer && row.answer.held -> row.answer.session_id
        row.kind == :task && row.task.attention == "message_unconfirmed" -> row.task.id
        true -> nil
      end

    Map.merge(row, %{
      held: held_in && Sessions.unconfirmed_input(held_in),
      waiting: if(row.kind == :task, do: Sessions.waiting_message(row.task)),
      said: if(row.kind == :task, do: Attention.message(row.task))
    })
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
  end

  @doc "Folds the group, or unfolds it."
  def collapse(socket), do: update(socket, :needs_collapsed, &(not &1))

  @doc """
  What the page reads out when message `seq` of `session_id` was answered
  from the list: the question's title and the answer.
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
  Gives the row `id` a new text box with `words` in it: none once its
  words have been sent, and the same ones when they were refused. The box
  is the browser's until then, so a change in the list never touches what
  is being typed, and what is sent names the matter the row showed when
  the reader began.
  """
  def refill(socket, id, words) do
    update(socket, :needs_boxes, fn boxes ->
      {n, _words} = Map.get(boxes, id, {0, nil})
      Map.put(boxes, id, {n + 1, words})
    end)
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
  thing that waits, and under them a quiet one for each that has its answer.
  It is always on the page, empty when nothing waits, so that the first
  row can grow in and the last shrink away (`TaskMotion`).
  When the row that has the keyboard's focus leaves, the focus goes to the
  row after it, or the one before, or to what `data-keep-focus` names.
  For a second after rows come or go, a tap on an answer is not sent, as
  another question may have moved under the finger, and the page says so
  (`data-guard-taps`, `assets/js/tap_guard.js`).

  A row's heading is a button that unfolds it. Unfolded, it shows the whole
  message or what the task asked or said last, its buttons, a box to type
  an answer in, and a link to the message, the pull request or the task. A
  question's own buttons send `react` as the message's do. The other
  buttons and the box send `answer_need` with the row's key.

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
  attr :boxes, :map, default: %{}

  def needs_group(assigns) do
    assigns = assign(assigns, :unfolded, opened(%{needs_open: assigns.open}))

    ~H"""
    <div
      id="needs"
      phx-hook="TaskMotion"
      data-motion={if(@motion, do: "on", else: "off")}
      data-keep-focus="tasks-heading tasks-search-input"
      data-guard-taps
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
        box={@boxes[row.id] || {0, nil}}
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
        box={@boxes[row.id] || {0, nil}}
      />
    </div>
    """
  end

  # The rows a heading's button unfolds, for its `aria-controls`.
  defp ids(rows), do: Enum.map_join(rows, " ", &("need-" <> &1.id))

  attr :row, :map, required: true
  attr :open?, :boolean, required: true
  attr :box, :any, required: true

  defp need(%{row: row} = assigns) do
    assigns =
      assign(assigns,
        id: "need-" <> row.id,
        key: NeedsActions.key(row),
        answered?: Needs.answered?(row),
        free?: not Needs.answered?(row) and row.held == nil and row.waiting == nil
      )

    ~H"""
    <div
      id={@id}
      data-need={@row.kind}
      data-answered={@answered?}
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
                :chain -> "hero-arrows-right-left"
                :pull_request -> "app-pull-request"
              end
            }
            class={"mt-0.5 size-5 shrink-0 " <> if(@row.later || @answered?, do: "text-ink-muted", else: "text-[color:var(--glass-warning)]")}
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
        <.about :if={!@answered?} id={@id} row={@row} />
        <p :if={@answered?} id={"#{@id}-answer"} class="mt-2 text-sm break-words">
          <span class="font-semibold">Your answer:</span> {@row.answer.words}
        </p>
        <.doubt :if={@row.held || unclear?(@row)} id={@id} row={@row} />
        <.reaction_options
          :if={@row.kind == :question and @free?}
          id={"#{@id}-reactions"}
          message={@row.seq}
          session={@row.session_id}
          options={@row.options}
          labelled
        />
        <div :if={@free? and offered(@row) != []} class="mt-2.5 flex flex-wrap gap-2">
          <.action
            :for={{action, label} <- offered(@row)}
            id={"#{@id}-#{action}"}
            data-need-send
            phx-click={send_from(@id)}
            phx-value-need={@row.id}
            phx-value-key={@key}
            phx-value-do={action}
          >
            {label}
          </.action>
        </div>
        <.reply_box
          :if={@free? and typed?(@row)}
          id={"#{@id}-box-#{elem(@box, 0)}-#{@row.answer && @row.answer.id}"}
          row={@row}
          key={@key}
          words={elem(@box, 1) || prefilled(@row)}
          toggle={@id}
        />
        <div class="mt-2.5 flex flex-wrap items-center gap-x-3 gap-y-1 border-t border-[color:var(--glass-line)] pt-2 text-xs text-ink-muted">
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

  # What a row that is no question is about.
  attr :id, :string, required: true
  attr :row, :map, required: true

  defp about(%{row: %{kind: :pull_request}} = assigns) do
    ~H"""
    <p id={"#{@id}-pull"} class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-sm">
      <.pr_link id={"#{@id}-link"} url={@row.url} />
      <span class="text-xs text-ink-muted">
        {checks(@row.state)}<span :if={@row.head}>, at commit
        <code id={"#{@id}-head"}>{String.slice(@row.head, 0, 7)}</code></span>
      </span>
    </p>
    <p :if={!@row.head} id={"#{@id}-no-head"} class="mt-1 text-xs text-ink-muted">
      GitHub has not said which commit this is at, so there is no button to merge it yet.
    </p>
    """
  end

  defp about(%{row: %{kind: :chain}} = assigns) do
    ~H"""
    <p id={"#{@id}-text"} class="text-sm break-words">
      These tasks message each other about {@row.chain.purpose || "their work"}. The exchange is
      paused because {limit(@row.chain.reason)}.
      <span :if={@row.chain.held > 0}>
        {if @row.chain.held == 1, do: "One message waits.", else: "#{@row.chain.held} messages wait."}
      </span>
    </p>
    """
  end

  defp about(%{row: %{kind: :task, waits: false}} = assigns) do
    ~H"""
    <.waiting_message :if={@row.waiting} session={@row.task} waiting={@row.waiting} terminal? />
    <p :if={!@row.waiting and !@row.held} id={"#{@id}-text"} class="text-sm break-words">
      {Attention.advice(@row.task.attention) || "The task needs a look."}
    </p>
    <pre
      :if={@row.said}
      id={"#{@id}-said"}
      tabindex="0"
      role="group"
      aria-label={
        if @row.task.attention == "blocked", do: "The end of its screen", else: "What it said last"
      }
      class="mt-2 max-h-64 overflow-auto whitespace-pre-wrap break-words rounded-xl bg-well p-2.5 text-xs text-ink inset-shadow-xs"
    >{@row.said}</pre>
    """
  end

  defp about(assigns), do: ~H""

  # An answer, or another message to the task, that may not have arrived.
  # While its input is held it is sent again or dropped; after that the
  # answer can only be given again, or be said to have arrived.
  attr :id, :string, required: true
  attr :row, :map, required: true

  defp doubt(assigns) do
    ~H"""
    <div id={"#{@id}-doubt"} class="mt-2.5 space-y-2 rounded-xl bg-well p-2.5 text-sm">
      <p class="break-words">
        <%= if @row.answer do %>
          <span class="font-semibold">{in_doubt(@row)} may or may not have arrived:</span>
          {@row.answer.words}
        <% else %>
          <span class="font-semibold">A message to the task may or may not have arrived:</span>
          {elem(@row.held, 0).body}
        <% end %>
      </p>
      <%= if @row.held do %>
        <p class="text-xs text-ink-muted">
          The terminal gave no answer when it was typed in. Sending it again could repeat it, and
          waits until the terminal's input box is empty.
        </p>
        <div class="flex flex-wrap gap-2">
          <.action
            :for={{action, label} <- [{"send_again", "Send again"}, {"drop", "Drop"}]}
            id={"#{@id}-#{action}"}
            data-need-send
            phx-click={settle(@row.held, action, @id)}
          >
            {label}
          </.action>
        </div>
      <% else %>
        <p class="text-xs text-ink-muted">It is not sent again unless you answer again.</p>
        <.action
          id={"#{@id}-arrived"}
          data-need-send
          phx-click={JS.push("need_arrived") |> JS.focus(to: "##{@id}-toggle")}
          phx-value-answer={@row.answer.id}
        >
          It arrived
        </.action>
      <% end %>
    </div>
    """
  end

  # The box belongs to the browser (`phx-update="ignore"`), with the key of
  # what the row was about when it was drawn. `refill/3` puts another in its
  # place, and so does an answer that comes or goes.
  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :key, :string, required: true
  attr :words, :string, required: true
  attr :toggle, :string, required: true

  defp reply_box(assigns) do
    ~H"""
    <div id={@id} phx-update="ignore" class="mt-2.5">
      <form id={"#{@id}-form"} phx-submit={send_from(@toggle)} class="flex items-center gap-2">
        <input type="hidden" name="need" value={@row.id} />
        <input type="hidden" name="key" value={@key} />
        <input
          type="text"
          id={"#{@id}-words"}
          name="words"
          value={@words}
          aria-label={"#{placeholder(@row)}: #{@row.title || "Untitled"}"}
          placeholder={placeholder(@row)}
          enterkeyhint="send"
          autocomplete="off"
          required
          class="glass-field min-h-9 w-full min-w-0 flex-1 rounded-xl px-3 text-sm outline-none pointer-coarse:min-h-11 pointer-coarse:text-base"
        />
        <.action type="submit" class="shrink-0">Send</.action>
      </form>
    </div>
    """
  end

  # The button or the box goes with the answer, so the focus moves to the
  # row's heading, which stays.
  defp send_from(row), do: JS.push("answer_need") |> JS.focus(to: "##{row}-toggle")

  defp settle({input, hold}, action, id),
    do: resolve(%{session: input.session_id, hold: hold, action: action, focus: "##{id}-toggle"})

  defp in_doubt(%{answer: %{earlier: false}}), do: "Your answer"
  defp in_doubt(%{kind: :task}), do: "Your answer to the question before this one"
  defp in_doubt(_row), do: "Your answer about an earlier commit"

  defp unclear?(row), do: match?(%{state: "unclear"}, row.answer)

  # A prompt in a terminal takes no message, and a paused chain is resumed
  # or ended.
  defp typed?(%{kind: :chain}), do: false
  defp typed?(%{kind: :task, task: %{attention: "blocked"}}), do: false
  defp typed?(_row), do: true

  # The words of an answer in doubt, to be sent again as they are or
  # changed. A button is pressed again instead, and what was said about an
  # earlier commit or question is not offered for this one.
  defp prefilled(%{answer: %{state: "unclear", earlier: false, chosen: nil, words: words}}),
    do: words

  defp prefilled(_row), do: ""

  # The buttons of a row that is no question, which has its own.
  defp offered(%{kind: :chain}),
    do: [{"resume", "Let them carry on"}, {"end", "End the exchange"}]

  defp offered(%{kind: :pull_request, head: head, state: state}) when is_binary(head) do
    case state do
      "failed" -> [{"fix", "Have the checks fixed"}]
      state when state in ["draft", "pending"] -> []
      _passed_or_none -> [{"merge", "Merge it"}]
    end
  end

  defp offered(_row), do: []

  defp placeholder(%{kind: :question}), do: "Answer in words"
  defp placeholder(%{kind: :task, waits: true}), do: "Answer the task"

  defp placeholder(%{kind: :task, task: task}),
    do: if(Sessions.Session.closed?(task), do: "Tell Joseph what to do", else: "Message the task")

  defp placeholder(_row), do: "Say what to do"

  # Why a chain was paused, from the limit it met.
  defp limit("chain_hops"), do: "it reached the limit on replies in one exchange"
  defp limit("chain_messages_per_hour"), do: "it reached the limit on messages in an hour"
  defp limit("identical_messages"), do: "the same message was sent again and again"
  defp limit("chain_wall_time"), do: "it reached the limit on time"
  defp limit(_reason), do: "it reached a limit"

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
      :if={!Needs.answered?(@row)}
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

  defp need_links(assigns) do
    ~H"""
    <.link
      :for={
        {task, n} <- Enum.with_index(if(@row.kind == :chain, do: @row.chain.tasks, else: [@row.task]))
      }
      id={if(n == 0, do: "#{@id}-task", else: "#{@id}-other-task")}
      navigate={"/sessions/#{task.id}"}
      class={[link_class(), n == 0 && "ml-auto"]}
    >
      {cond do
        @row.kind == :chain -> "Open #{task.name || "Untitled task"}"
        task.attention == "blocked" -> "Answer in its terminal"
        true -> "Open task"
      end}
      <.icon name="hero-chevron-right-micro" class="size-3.5" />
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

  defp why(%{answer: %{state: "answered", words: words}}),
    do: "you answered “#{String.slice(words, 0, 80)}”"

  defp why(%{answer: %{state: "unclear"}}), do: "your answer may not have arrived"
  defp why(%{kind: :chain}), do: "their messages are paused"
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

  # What GitHub last said of a pull request, in the row's words.
  defp checks("passed"), do: "checks passed"
  defp checks("failed"), do: "checks failed"
  defp checks("pending"), do: "checks running"
  defp checks("draft"), do: "draft"
  defp checks(_open), do: "no checks"
end
