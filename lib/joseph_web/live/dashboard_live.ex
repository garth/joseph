defmodule JosephWeb.DashboardLive do
  @moduledoc """
  The front page: the conversation with Joseph, what is waiting for the
  user's decision, and the tasks.

  The tasks are listed in groups (Queued, Active, Paused, Finished and
  Archived), each newest first, twenty to a page, and the database cuts the
  page out. A group's header closes it or opens it again; a closed group's
  tasks are not read. Every group is open but Archived. The page is in the
  address (`?page=2`, with `collapsed=paused+finished` for the groups the
  user closed, `expanded=archived` for Archived opened, and `search=` with
  the text of a search), so a reload or the back button comes back to it,
  and nothing about it is saved on the server. A task
  that waits for someone and is not on the page being read is listed above
  it, so paging hides none of those.

  While the page is open, a task on it changes where it stands. A new task
  joins the first page at once. On a later page the list is left as the
  reader has it, and a line offers the new tasks instead.

  A click on a task's card filters the conversation to Joseph's messages
  about that task: those whose `user_notified` event lists the task's ID
  under `tasks` (see `Joseph.Projects.tags/2`). The user's own messages
  are left out while filtered, since nothing records which task they were
  about. The filter is in the address too (`?task=<id>`), and an ID that
  names no task, or an archived one, is dropped from it. New messages
  about other things are counted while the filter is on, and the count
  is shown on the control that clears it. The card has a link of its own
  to the task's session page. Every link that changes the page, the
  archived tasks, the search or the filter is made by `tasks_path/4` and
  keeps the other three.

  The conversation is drawn a page at a time: the latest hundred messages
  of what the filter shows, and a hundred more above them each time the
  reader nears the first of them or presses the line at the head of the
  list. `shown_ids` holds the number of every message the filter shows and
  `loaded_from` the number of the first one on the page, so every message
  from there on is on the page and none before it is. A reply's quote that
  leads to a message before the page loads the messages back to it
  (`show_message`).
  """

  use JosephWeb, :live_view

  import JosephWeb.AttachmentComponents
  import JosephWeb.ComposerComponents
  import JosephWeb.ConversationComponents, only: [bubble: 1, marker: 1, message: 2]
  import JosephWeb.NeedsComponents, only: [needs_group: 1]

  alias Joseph.Coordinator
  alias Joseph.Drafts
  alias Joseph.Reactions
  alias Joseph.Replies
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks
  alias Joseph.Topics
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Icons
  alias Joseph.Workspaces.Workspace
  alias JosephWeb.AttachmentUploads
  alias JosephWeb.NeedsActions
  alias JosephWeb.NeedsComponents

  require Logger

  # The groups of the list by the names the address gives them. Archived
  # starts closed.
  @group_names Map.new(Sessions.groups(), &{Atom.to_string(&1), &1})
  @collapsed_by_default MapSet.new([:archived])

  # The messages drawn at first, and the messages each step back adds
  # above them.
  @page_size 100
  # The messages loaded before one that a reply's quote leads to, so that
  # it does not stand at the very head of the list.
  @lead_in 5
  # The line at the head of the list that loads earlier messages. It is an
  # item of the stream, so that it can be put first again when messages are
  # added above it and taken away with the last of them.
  @earlier %{id: "earlier", who: :earlier}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Sessions.subscribe_all()
    if connected?(socket), do: Drafts.subscribe()
    if connected?(socket), do: Joseph.Needs.subscribe()
    if connected?(socket), do: Icons.subscribe()

    socket =
      socket
      |> assign(:page_title, "Dashboard")
      |> assign(:form, message_form())
      |> assign(:page, nil)
      |> assign(:collapsed, @collapsed_by_default)
      |> assign(:group_counts, %{})
      |> assign(:matching_count, 0)
      |> assign(:page_groups, %{})
      |> assign(:pager_tones, %{before: nil, after: nil})
      |> assign(:search, "")
      |> assign(:search_open?, false)
      |> assign(:filter, nil)
      |> assign(:topic, nil)
      |> assign(:topics, [])
      |> assign(:card_topics, %{})
      |> assign(:unseen, %{})
      |> assign(:shown_ids, MapSet.new())
      |> assign(:loaded_from, nil)
      |> assign(:earlier?, false)
      |> assign(:pinned, MapSet.new())
      |> assign(:hidden_count, 0)
      |> assign(:filter_status, "")
      |> assign(:task_action_status, "")
      |> assign(:last_card_action, nil)
      |> assign(:task_motion, false)
      |> assign(:message_motion, false)
      # The message of Joseph's the next message replies to
      # (`Joseph.Replies.resolve/2`), or nil.
      |> assign(:reply_to, nil)
      |> stream_configure(:tasks, dom_id: &task_dom_id/1)
      |> stream(:messages, [])
      # The messages are read in handle_params, which knows the filter.
      |> load_coordinator(:keep)
      |> NeedsComponents.init()
      |> load_permissions()
      |> load_drafts()
      |> AttachmentUploads.init()

    {:ok, socket}
  end

  # The page of tasks, the groups that are closed or opened, the search and
  # the task or topic the conversation is filtered by come from the address. A search in
  # the address opens the search box; one taken out of it, by the back
  # button, leaves the box as it is. A change of filter alone leaves the
  # list as it is, apart from the two cards it concerns.
  @impl true
  def handle_params(params, _uri, socket) do
    first? = socket.assigns.page == nil
    page = page_number(params["page"])
    collapsed = collapsed_groups(params)
    search = search_text(params["search"])

    # A group opened or closed changes the list in place, and its tasks
    # grow in or shrink away. The first load, another page or a search
    # draws the list afresh, with no motion.
    redrawn? = first? or page != socket.assigns.page or search != socket.assigns.search
    listing? = redrawn? or collapsed != socket.assigns.collapsed

    was = socket.assigns.filter
    was_view = view_key(socket.assigns)
    # A topic and a task are one or the other: with both, the topic stays.
    topic = filter_topic(params["topic"], socket.assigns.coordinator)
    filter = if topic, do: nil, else: filter_task(params["task"], socket.assigns.coordinator)

    socket =
      socket
      |> assign(:page, page)
      |> assign(:collapsed, collapsed)
      |> assign_search(search)
      |> assign(:filter, filter)
      |> assign(:topic, topic)
      |> update(:unseen, &seen_in(&1, topic))

    socket =
      cond do
        listing? -> load_tasks(socket, not redrawn?)
        filter_id(was) != filter_id(filter) -> refresh_cards(socket, [was, filter])
        true -> socket
      end

    # A page that was turned to, or a search, starts at its top. A group
    # opened or closed leaves the list where the reader has it.
    socket =
      if redrawn? and not first?, do: push_event(socket, "tasks:page", %{}), else: socket

    socket =
      if first? or was_view != view_key(socket.assigns),
        do: filtered(socket),
        else: socket

    # A task or a topic that cannot be filtered by is taken out of the
    # address, and so is a task beside a topic.
    socket =
      if (params["task"] && !filter) || (params["topic"] && !topic),
        do:
          push_patch(socket,
            to:
              tasks_path(
                socket.assigns.page,
                collapsed,
                search,
                conv_filter(socket.assigns)
              ),
            replace: true
          ),
        else: socket

    {:noreply, socket}
  end

  # The task named by the address, if it is one the conversation can be
  # filtered by: a task that exists and is not archived.
  defp toolbar_status?(%{attention: attention}) when is_binary(attention), do: true
  defp toolbar_status?(%{status: status}), do: status not in ~w(idle starting running)

  # Whether the "Working" line shows, as the word its `data-shown` carries.
  defp busy_shown(%Session{status: status}), do: to_string(status in ~w(starting running))

  defp filter_task(id, coordinator) when is_binary(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Session{kind: kind, status: status} = session
         when kind != "coordinator" and status != "archived" <- Sessions.get_session(id) do
      %{
        id: session.id,
        name: session_title(session),
        topics: task_topics(session.id, coordinator)
      }
    else
      _ -> nil
    end
  end

  defp filter_task(_id, _coordinator), do: nil

  # A task's topics, with the colours the conversation in use gives them.
  defp task_topics(task_id, coordinator) do
    [task_id] |> Topics.of_tasks(coordinator_id(coordinator)) |> Map.get(task_id, [])
  end

  defp coordinator_id(%Session{id: id}), do: id
  defp coordinator_id(_none), do: nil

  # The topic named by the address, if it is one of the conversation in use.
  defp filter_topic(id, %Session{id: session_id}) when is_binary(id) do
    with {id, ""} <- Integer.parse(id),
         %Topics.Topic{} = topic <- Topics.get(session_id, id) do
      %{id: topic.id, name: topic.name, colour: topic.colour}
    else
      _ -> nil
    end
  end

  defp filter_topic(_id, _coordinator), do: nil

  # What the conversation is filtered by: `{:topic, topic}`, `{:task,
  # task}` or nothing.
  defp view(%{topic: %{} = topic}), do: {:topic, topic}
  defp view(%{filter: %{} = task}), do: {:task, task}
  defp view(_assigns), do: nil

  # The same, as a string that changes when the filter does: for the
  # messages' data-filter, which ScrollBottom watches.
  defp view_key(assigns) do
    case view(assigns) do
      {:topic, %{id: id}} -> "topic-#{id}"
      {:task, %{id: id}} -> id
      nil -> nil
    end
  end

  defp filter_id(nil), do: nil
  defp filter_id(%{id: id}), do: id

  # The conversation is read again for the filter that is now on, and a
  # screen reader is told what it shows.
  defp filtered(socket) do
    socket = socket |> assign(:hidden_count, 0) |> load_coordinator()

    count = messages_count(socket.assigns.shown_count_messages)

    status =
      case view(socket.assigns) do
        nil -> "Showing the whole conversation."
        {:topic, topic} -> "Showing #{count} in the topic #{topic.name}."
        {:task, filter} -> "Showing #{count} about #{filter.name}."
      end

    assign(socket, :filter_status, status)
  end

  defp messages_count(0), do: "no messages"
  defp messages_count(1), do: "1 message"
  defp messages_count(count), do: "#{count} messages"

  # Draws again the cards of the tasks the filter was and is now on, in
  # whichever of the two lists they are.
  defp refresh_cards(socket, filters) do
    for %{id: id} <- filters, session = Sessions.get_session(id), reduce: socket do
      socket ->
        if MapSet.member?(socket.assigns.page_ids, id),
          do: stream_insert(socket, :tasks, card(session, socket)),
          else: socket
    end
  end

  defp page_number(text) when is_binary(text) do
    case Integer.parse(text) do
      {number, ""} when number >= 1 -> number
      _ -> 1
    end
  end

  defp page_number(_other), do: 1

  @search_limit 100

  defp assign_search(socket, text) do
    search = search_text(text)

    socket
    |> assign(:search, search)
    |> assign(:search_open?, search != "" or socket.assigns.search_open?)
    |> assign(:search_form, to_form(%{"text" => search}, as: :search))
  end

  defp search_text(text) when is_binary(text),
    do: text |> String.trim() |> String.slice(0, @search_limit)

  defp search_text(_other), do: ""

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:home} fill>
      <:actions>
        <%!-- Only below the lg width, where the tasks are in a panel. --%>
        <button
          type="button"
          id="tasks-open"
          phx-click={open_tasks()}
          aria-label={tasks_button_label(@task_summary, @attention_count)}
          aria-controls="tasks-panel"
          aria-expanded="false"
          title="Tasks"
          class="glass-btn glass-btn-quiet glass-btn-icon lg:hidden"
        >
          <.icon name="hero-queue-list" class="size-5" />
          <span
            :if={@attention_count > 0}
            id="tasks-attention"
            class="absolute right-0.5 top-0.5 grid h-4 min-w-4 place-items-center rounded-full bg-warning px-1 text-[10px] font-bold tabular-nums text-warning-content"
          >
            {@attention_count}
          </span>
          <%!-- Where the tasks stand, all together: pending, running or
          done. The count above stands in for it while a task waits for
          the user, in the same colour. The button's label says it in
          words. --%>
          <span
            :if={@attention_count == 0 and @task_summary.state != :none}
            id="tasks-state"
            data-state={@task_summary.state}
            aria-hidden="true"
            class="tasks-dot"
          />
        </button>
      </:actions>
      <%!-- The page is as tall as the screen and does not scroll. The
      messages scroll inside the conversation and the tasks inside their
      own box, each from the top edge of the page to the bottom one, under
      the glass that floats over them: the header, a strip above each list
      and a bar below it (the "scrolling under the glass" rules in
      app.css). The Underlay hook measures what floats, and the lists are
      padded by as much. --%>
      <.topic_panel
        :if={@coordinator}
        topic={@topic}
        task={@filter}
        topics={@topics}
        unread={unseen_topics(@unseen)}
        all_path={tasks_path(@page, @collapsed, @search)}
        topic_path={&tasks_path(@page, @collapsed, @search, {:topic, &1})}
      />
      <div
        id="dashboard"
        class="relative h-full min-h-0 lg:grid lg:grid-cols-[minmax(0,1fr)_24rem] lg:gap-4"
      >
        <%!-- Files dropped anywhere on the conversation are attached to the
        message being written. There is no panel behind the messages: they
        sit on the page, and the strip above them and the message box are
        glass of their own. --%>
        <section
          id="conversation"
          phx-drop-target={@uploads.attachments.ref}
          data-drop-label="Drop files to attach them"
          class="under attach-drop"
        >
          <div
            id="conversation-top"
            phx-hook="Underlay"
            data-underlay="--under-top"
            class="under-top"
          >
            <%!-- On a narrow screen the two buttons are icons only, so that they
            stay on one line. Their names are in aria-label and title. When
            the bar is still short of room, the model label gives way before
            the topic button (shrink-[1000]), so the topic's name stays
            readable. --%>
            <header class="glass flex min-h-13 items-center gap-1 rounded-2xl py-1.5 pl-4 pr-2">
              <h1 class="sr-only">Conversation with Joseph</h1>
              <.topic_button
                :if={@coordinator}
                topic={@topic}
                task={@filter}
                unseen?={@unseen != %{}}
              />
              <%!-- Idle, starting and running need no chip: the "Working" line above
              the composer is the cue for a turn. Anything else, and a session
              flagged as needing a look, still shows. --%>
              <.status
                :if={@coordinator && toolbar_status?(@coordinator)}
                status={@coordinator.status}
                attention={@coordinator.attention}
              />
              <span
                :if={@coordinator && @coordinator.harness}
                id="coordinator-settings"
                class="ml-1 min-w-0 shrink-[1000] truncate text-xs text-ink-faint"
              >
                {model_label(@coordinator)}<span
                  :if={effort_label(@coordinator)}
                  id="coordinator-effort"
                  class="hidden sm:inline"
                > · {effort_label(@coordinator)}</span>
              </span>
              <button
                :if={@coordinator}
                type="button"
                id="new-conversation"
                phx-click="new_conversation"
                data-confirm="Reset the conversation?"
                data-confirm-detail="Joseph starts afresh, and this one is kept in History. Tasks carry on."
                data-confirm-action="Reset"
                data-confirm-tone="danger"
                aria-label="Reset conversation"
                title="Reset conversation"
                class={["ml-auto", header_button_class()]}
              >
                <.icon name="hero-arrow-path-mini" class="size-5 sm:size-4" />
                <span class="hidden sm:inline">Reset conversation</span>
              </button>
              <.link
                :if={@coordinator}
                id="coordinator-session-link"
                navigate={~p"/sessions/#{@coordinator.id}"}
                aria-label="Terminal and log"
                title="Terminal and log"
                class={header_button_class()}
              >
                <.icon name="hero-command-line-mini" class="size-5 sm:size-4" />
                <span class="hidden sm:inline">Terminal and log</span>
              </.link>
            </header>

            <.conversation_filter
              :if={@filter}
              filter={@filter}
              hidden_count={@hidden_count}
              clear_path={tasks_path(@page, @collapsed, @search)}
            />
          </div>
          <%!-- Read out when the filter changes. --%>
          <p id="conversation-filter-status" role="status" class="sr-only">{@filter_status}</p>

          <%!-- The list is as tall as the page. It reaches a little past the
          conversation's sides (and to the screen's edges on a phone), so
          the shadows of the messages are not cut off. --%>
          <div
            id="messages"
            phx-update="stream"
            phx-hook="ScrollBottom"
            data-motion={if(@message_motion, do: "on", else: "off")}
            data-jump="messages-jump"
            data-filter={view_key(assigns)}
            data-earlier={to_string(@earlier?)}
            aria-label={messages_label(view(assigns))}
            tabindex="-1"
            class="under-scroll -mx-2 space-y-3.5 overflow-y-auto px-2 outline-none"
          >
            <div
              id="messages-empty"
              data-motion-skip
              class="hidden h-full flex-col items-center justify-center text-center text-sm only:flex"
            >
              <%= cond do %>
                <% @topic -> %>
                  <div
                    id="messages-empty-topic"
                    class="glass flex max-w-sm flex-col items-center gap-2 px-6 py-6 text-ink-muted"
                  >
                    <.icon name="hero-tag" class="size-7 text-ink-faint" />
                    <p class="font-medium text-ink">No messages in {@topic.name} yet</p>
                    <p class="text-xs">
                      Messages show here as soon as they are filed under this topic.
                    </p>
                    <.link
                      id="messages-empty-topic-clear"
                      patch={tasks_path(@page, @collapsed, @search)}
                      phx-click={JS.focus(to: "#messages")}
                      class="glass-btn mt-1 min-h-11 text-xs text-primary"
                    >
                      Show all topics
                    </.link>
                  </div>
                <% @filter -> %>
                  <%!-- Unlike an empty conversation, this says what is left out
                and offers the way back to it. --%>
                  <div
                    id="messages-empty-filtered"
                    class="glass flex max-w-sm flex-col items-center gap-2 px-6 py-6 text-ink-muted"
                  >
                    <.icon name="hero-funnel" class="size-7 text-ink-faint" />
                    <p class="font-medium text-ink">No messages about this task yet</p>
                    <p class="text-xs">
                      Joseph's messages about it will appear here. Older messages that
                      name no task are only in the whole conversation.
                    </p>
                    <.link
                      id="messages-empty-clear"
                      patch={tasks_path(@page, @collapsed, @search)}
                      phx-click={JS.focus(to: "#messages")}
                      class="glass-btn mt-1 min-h-11 text-xs text-primary"
                    >
                      Show the whole conversation
                    </.link>
                  </div>
                <% true -> %>
                  <div class="glass flex max-w-sm flex-col items-center gap-2 px-6 py-6 text-ink-muted">
                    <.icon name="hero-chat-bubble-left-right" class="size-8 text-ink-faint" />
                    <p>
                      Tell Joseph what you want done. It hands the work to a task and reports back.
                    </p>
                  </div>
              <% end %>
            </div>
            <%!-- The first item is the line that loads earlier messages,
            while there are any (`@earlier`). ScrollBottom presses it as the
            reader nears it, and passes it over as it does the empty line
            (`data-motion-skip`). --%>
            <div
              :for={{id, message} <- @streams.messages}
              id={id}
              data-own={message.who == :user}
              data-motion-skip={message.who == :earlier}
              class={[
                "flex",
                message.who == :user && "justify-end",
                message.who in [:marker, :earlier] && "justify-center"
              ]}
            >
              <button
                :if={message.who == :earlier}
                type="button"
                id={"#{id}-button"}
                phx-click="earlier"
                phx-value-by="button"
                class="glass-btn min-h-10 gap-1.5 text-xs"
              >
                <.icon name="hero-arrow-up-mini" class="size-4" /> Earlier messages
              </button>
              <.marker :if={message.who == :marker} id={id} message={message} />
              <.bubble
                :if={message.who not in [:marker, :earlier]}
                id={id}
                message={message}
                reply={@coordinator != nil}
                conversation={@coordinator && @coordinator.conversation}
              />
            </div>
          </div>

          <%!-- What floats over the end of the list: the button that goes to
          the latest message, the line that says Joseph is at work, the
          countdown before the assistant gesture's words are sent, and the
          message box. The line and the countdown float above the stack
          (`data-underlay-float`), so the frost behind the message box does
          not grow when one shows. They are always drawn while Joseph is there,
          and `data-shown` says whether each shows, so that app.css can
          fade it in and out while the list's end slides to make room. The
          countdown is next to the message box and never moves, since its
          buttons have three seconds to be hit; the line stands above it
          when both show. --%>
          <div
            id="conversation-bottom"
            phx-hook="Underlay"
            data-underlay="--under-bottom"
            class="under-bottom"
          >
            <.jump_to_end id="messages-jump" label="Go to the latest message" />

            <div
              :if={@coordinator}
              id="coordinator-busy"
              data-underlay-float
              data-shown={busy_shown(@coordinator)}
              class="under-float glass flex items-center gap-2 rounded-full px-3 py-1 text-xs text-ink-muted"
            >
              <span class="size-1.5 rounded-full bg-info motion-safe:animate-pulse" />
              {if @coordinator.status == "starting", do: "Starting", else: "Working"}
            </div>

            <.assist_countdown
              :if={@coordinator != nil and Joseph.Dictation.enabled?()}
              id="message"
            />

            <div :if={!@coordinator} id="coordinator-missing" class="glass p-4">
              <p class="mb-2 text-sm text-ink-muted">Joseph is not running.</p>
              <.action id="start-coordinator" variant="primary" phx-click="start_coordinator">
                Start Joseph
              </.action>
            </div>

            <%!-- The stash button sits inside the box after the paperclip.
            Its place is kept while one of its buttons shows. When none does
            (an empty box and nothing stashed, `data-empty`), the place goes
            and the paperclip sits at the right-hand end. The server draws
            it, because it has the count; the browser marks the box with
            `has-text`, and app.css shows one button by that. --%>
            <.composer
              :if={@coordinator}
              id="message"
              joseph
              form={@form}
              upload={@uploads.attachments}
              notice={@attachment_notice}
              unconfirmed={@unconfirmed_files}
              class="glass p-2.5"
              data-keep="joseph:message"
              aria-label="Message to Joseph"
              placeholder="Message Joseph"
            >
              <.drafts drafts={@drafts} open?={@drafts_open?} to_delete={@draft_to_delete} />
              <:above>
                <.reply_line :if={@reply_to} reply={@reply_to} />
              </:above>
              <:after_box>
                <%!-- Read out when it changes, so a screen reader hears that a
                draft was stashed and how many there are. --%>
                <span id="drafts-status" role="status" class="sr-only">{@drafts_status}</span>
              </:after_box>
            </.composer>
          </div>
          <.attach_form
            :if={@coordinator}
            id="attach-form"
            upload={@uploads.attachments}
            box="message-body"
          />
        </section>

        <%!-- Below the lg width the aside is not a box of its own: a request
        for a decision floats under the header, above the conversation's own
        strip, and the tasks are in a sheet that slides in from the right.
        At the lg width it is the tasks' column, as tall as the page, with
        the requests floating at its head. --%>
        <aside class="contents lg:relative lg:block lg:h-full lg:min-h-0">
          <%!-- The requests take no more than half of the screen's height
          (.permissions-stack in app.css) and scroll past that, so the
          conversation and the tasks keep their room. One card always fits
          whole, with its answer buttons: a long command scrolls inside it.
          The Underlay hook tells the lists and their upper stacks
          (`data-underlay-for`) how much they take.
          The padding leaves space for the cards' shadows and outlines.
          They are on z-20, one above the stacks that float over the lists
          (z-10 in app.css). At the lg width the tasks' upper stack comes
          later in the page and its frost runs up to the top of the screen,
          so on the same level it was drawn over the requests and blurred
          them. Below the scrim of the phone's task sheet (z-30). --%>
          <.message_status unconfirmed?={@unconfirmed != nil} waiting?={@waiting != nil} />
          <section
            :if={(@permissions != [] or @unconfirmed) || @waiting}
            id="permissions"
            phx-hook="Underlay"
            data-underlay="--permissions-space"
            data-underlay-for="#conversation-top, #messages, #tasks-top, #tasks-scroll"
            class="pointer-events-none absolute inset-x-0 top-(--app-bar-space) z-20 pb-2"
          >
            <div class="pointer-events-auto -m-1 permissions-stack space-y-2 overflow-y-auto overscroll-contain p-1">
              <h2 class="glass-strip">Needs your decision</h2>
              <.unconfirmed_message
                :if={@unconfirmed}
                input={elem(@unconfirmed, 0)}
                hold={elem(@unconfirmed, 1)}
                who="Joseph"
                terminal?
              />
              <.waiting_message
                :if={@waiting}
                session={@coordinator}
                waiting={@waiting}
                who="Joseph"
                terminal?
              />
              <.permission
                :for={{event, name, topics} <- @permissions}
                event={event}
                views={@permission_views}
                session_name={name}
                topics={topics}
              />
            </div>
          </section>

          <div
            id="tasks-backdrop"
            aria-hidden="true"
            phx-click={close_tasks()}
            class={[
              "glass-scrim invisible fixed inset-0 z-30 opacity-0 lg:hidden",
              "transition-[opacity,visibility] duration-200 motion-reduce:transition-none",
              "data-[open]:visible data-[open]:opacity-100"
            ]}
          >
          </div>

          <%!-- Only the slide is animated on the way in, so the panel can take
          the focus at once. On the way out it stays visible until the slide
          has finished. Below the lg width the panel is a sheet with no
          panel of its own (app.css): the cards lie on the scrim's blur. Its
          header and its pager float, and the list scrolls under them from
          the top of the sheet to the bottom. --%>
          <section
            id="tasks-panel"
            aria-label="Tasks"
            phx-window-keydown={close_tasks()}
            phx-key="escape"
            data-side="right"
            class={[
              "under glass glass-sheet",
              "max-lg:invisible max-lg:fixed max-lg:inset-y-0 max-lg:right-0 max-lg:z-40",
              "max-lg:h-auto max-lg:w-[min(22rem,88vw)] max-lg:translate-x-full",
              "max-lg:transition-[translate,visibility] max-lg:duration-200",
              "motion-reduce:transition-none",
              "max-lg:data-[open]:visible max-lg:data-[open]:translate-x-0",
              "max-lg:data-[open]:transition-[translate]"
            ]}
          >
            <div id="tasks-top" phx-hook="Underlay" data-underlay="--under-top" class="under-top">
              <%!-- The magnifying glass opens the search in place of the
              heading. The TaskSearch hook opens and closes it in the browser,
              so the box can take the focus inside the tap (a phone only shows
              its keyboard then), and tells the server, which draws it the
              same way from then on. The box beside it shows or hides the
              archived tasks.

              The search box grows out of the magnifying glass: one box,
              anchored where the button sits, widens over the heading while
              the field fades in, and the glass, drawn once at the box's left
              edge, travels with it. Closing runs the same the other way.
              Only CSS moves it (ease-out to open, ease-in to close), and the
              row the box lives in keeps its width, so the buttons beside it
              never move. The field turns visible at once on the way in, so
              the hook can focus it in the same tap, and stays visible until
              it has faded on the way out. --%>
              <div
                id="tasks-header"
                phx-hook="TaskSearch"
                data-open={@search_open? && "true"}
                class="group/search glass flex min-h-13 items-center gap-0.5 rounded-2xl py-1 px-1.5"
              >
                <div id="tasks-search-row" class="relative flex min-w-0 flex-1 self-stretch">
                  <h2
                    id="tasks-heading"
                    tabindex="-1"
                    class={[
                      "flex flex-1 items-center gap-2 pl-2.5 pr-12 text-xs font-bold uppercase tracking-wider text-ink-muted outline-none",
                      "transition-opacity duration-150 ease-in motion-reduce:duration-0",
                      "group-data-[open]/search:invisible group-data-[open]/search:opacity-0 group-data-[open]/search:ease-out",
                      "group-data-[open]/search:transition-[opacity,visibility]"
                    ]}
                  >
                    Tasks <span id="task-count" class="tabular-nums">{@task_count}</span>
                  </h2>
                  <div
                    id="tasks-search-box"
                    class={[
                      "absolute right-0 top-1/2 size-10 -translate-y-1/2 pointer-coarse:size-11",
                      "transition-[width] duration-220 ease-in motion-reduce:duration-0",
                      "group-data-[open]/search:w-full group-data-[open]/search:ease-out"
                    ]}
                  >
                    <button
                      type="button"
                      id="tasks-search-open"
                      aria-label="Search tasks"
                      aria-controls="tasks-search"
                      aria-expanded={to_string(@search_open?)}
                      title="Search tasks"
                      class="peer/opener glass-btn glass-btn-quiet glass-btn-icon absolute inset-y-0 left-0 group-data-[open]/search:invisible"
                    ></button>
                    <.form
                      for={@search_form}
                      id="tasks-search"
                      role="search"
                      phx-change="search"
                      phx-submit="search"
                      class={[
                        "invisible absolute inset-0 opacity-0",
                        "transition-[opacity,visibility] duration-220 ease-in motion-reduce:duration-0",
                        "group-data-[open]/search:visible group-data-[open]/search:opacity-100 group-data-[open]/search:ease-out",
                        "group-data-[open]/search:transition-opacity"
                      ]}
                    >
                      <label for="tasks-search-input" class="sr-only">Search tasks</label>
                      <input
                        type="search"
                        id="tasks-search-input"
                        name={@search_form[:text].name}
                        value={@search_form[:text].value}
                        phx-debounce="250"
                        maxlength="100"
                        autocomplete="off"
                        autocapitalize="off"
                        spellcheck="false"
                        enterkeyhint="search"
                        placeholder="Name, repository or branch"
                        class="glass-input h-full rounded-full pl-10 pr-10 pointer-coarse:pl-11 [&::-webkit-search-cancel-button]:appearance-none"
                      />
                      <button
                        type="button"
                        id="tasks-search-close"
                        aria-label="Close the search"
                        title="Close the search"
                        class={[
                          "absolute inset-y-0 right-0 grid w-10 cursor-pointer place-items-center rounded-r-full text-ink-muted transition",
                          "hover:text-ink focus-visible:outline-2 focus-visible:outline-offset-[-2px] focus-visible:outline-primary"
                        ]}
                      >
                        <.icon name="hero-x-mark-mini" class="size-4" />
                      </button>
                    </.form>
                    <%!-- The one magnifying glass: the button's while closed,
                    the field's while open. It sits at the box's left edge, so
                    it slides as the box widens. --%>
                    <.icon
                      name="hero-magnifying-glass"
                      class="pointer-events-none absolute left-2.5 top-1/2 size-5 -translate-y-1/2 pointer-coarse:left-3 text-ink-muted transition-colors duration-220 peer-hover/opener:text-ink motion-reduce:duration-0 group-data-[open]/search:text-ink-faint"
                    />
                  </div>
                </div>
                <button
                  type="button"
                  id="tasks-close"
                  phx-click={close_tasks()}
                  aria-label="Close the tasks"
                  title="Close"
                  class="glass-btn glass-btn-quiet glass-btn-icon shrink-0 lg:hidden"
                >
                  <.icon name="hero-x-mark" class="size-5" />
                </button>
              </div>
            </div>

            <%!-- The list. It reaches a little past the column's sides, so
            that the cards' shadows and focus outlines are not cut off: a box
            that scrolls clips what is drawn outside it. --%>
            <div
              id="tasks-scroll"
              class="under-scroll space-y-2 pl-2 pr-[calc(0.5rem+env(safe-area-inset-right))] lg:-mx-2 lg:pr-2"
            >
              <%!-- New tasks belong on the first page. On a later one the list
              stays as the reader has it, and this says what has come. --%>
              <.link
                :if={@new_count > 0}
                id="tasks-new"
                patch={tasks_path(1, @collapsed, @search, conv_filter(assigns))}
                class="glass-btn glass-btn-primary flex min-h-10 w-full text-xs"
              >
                <.icon name="hero-arrow-up-mini" class="size-4" />
                {new_tasks_label(@new_count)}
              </.link>
              <%!-- What an archive or unarchive from a card did, read out. --%>
              <p id="tasks-action-status" role="status" class="sr-only">
                {@task_action_status}
              </p>
              <%!-- What a search found, read out as it changes. --%>
              <p id="tasks-search-status" role="status" class="sr-only">
                {search_status(@search, @matching_count)}
              </p>
              <p
                :if={@search != "" and @matching_count == 0}
                id="tasks-no-match"
                class="glass glass-card glass-solid p-6 text-center text-sm break-words text-ink-muted"
              >
                No tasks match “{@search}”.
              </p>
              <%!-- What waits for the user, above the tasks. --%>
              <.needs_group
                rows={@needs}
                count={@needs_count}
                open={@needs_open}
                collapsed={@needs_collapsed}
                motion={@needs_motion}
                later={@needs_later}
                later_open={@needs_later_open}
                details={@needs_details}
                notes={@needs_notes}
                cards={waiting_cards(@permissions, @unconfirmed, @waiting)}
              />
              <%!-- While searching, app.css hides the line for an empty list:
              the one above says what there is. --%>
              <div
                id="tasks"
                phx-update="stream"
                phx-hook="TaskMotion"
                data-motion={if(@task_motion, do: "on", else: "off")}
                data-searching={@search != "" && "true"}
                class="space-y-2"
              >
                <div
                  id="tasks-empty"
                  data-motion-skip
                  class="glass glass-card glass-solid hidden p-6 text-center text-sm text-ink-muted only:block"
                >
                  No tasks yet.
                </div>
                <%= for {id, item} <- @streams.tasks do %>
                  <h3
                    :if={Map.has_key?(item, :heading)}
                    id={id}
                    class={["glass-strip p-0 normal-case tracking-normal", group_tone(item.heading)]}
                  >
                    <%!-- The whole header is the button. --%>
                    <button
                      type="button"
                      id={"#{id}-toggle"}
                      phx-click="toggle_group"
                      phx-value-group={item.heading}
                      aria-expanded={to_string(not item.collapsed?)}
                      aria-controls="tasks"
                      class="flex min-h-9 w-full cursor-pointer items-center justify-between gap-2 rounded-[inherit] pr-3 pl-[0.8rem] text-left focus-visible:outline-2 focus-visible:outline-offset-[-2px] focus-visible:outline-primary"
                    >
                      <span>
                        {group_title(item.heading)}
                        <span class="tabular-nums" id={"#{id}-count"}>{item.count}</span>
                      </span>
                      <.icon
                        name="hero-chevron-down-mini"
                        class={"size-4 shrink-0 transition-transform " <> if(item.collapsed?, do: "-rotate-90", else: "")}
                      />
                    </button>
                  </h3>
                  <.task_card :if={Map.has_key?(item, :session)} id={id} task={item} />
                <% end %>
              </div>
            </div>

            <%!-- The pager floats over the end of the list, as the message
            box does over the conversation. The two controls are as tall as
            a finger needs. The one that leads nowhere is still shown,
            greyed, so the other does not move. --%>
            <div
              id="tasks-bottom"
              phx-hook="Underlay"
              data-underlay="--under-bottom"
              class="under-bottom"
            >
              <nav
                :if={@listed_count > 0}
                id="tasks-pager"
                aria-label="Pages of tasks"
                class="glass flex items-center justify-between gap-2 p-2 text-xs text-ink-muted"
              >
                <.page_link
                  id="tasks-previous"
                  to={
                    @page > 1 &&
                      tasks_path(
                        @page - 1,
                        @collapsed,
                        @search,
                        conv_filter(assigns)
                      )
                  }
                  label={pager_label("Previous page, newer tasks", @pager_tones.before)}
                  tone={@pager_tones.before}
                  dot={:after}
                >
                  <.icon name="hero-chevron-left-mini" class="size-4" /> Previous
                </.page_link>
                <p id="tasks-range" class="min-w-0 text-center tabular-nums" aria-live="polite">
                  {range_label(@page, @shown_count, @listed_count)}
                  <span class="block text-[10px] text-ink-faint">
                    Page {@page} of {@page_count}
                  </span>
                </p>
                <.page_link
                  id="tasks-next"
                  to={
                    @page < @page_count &&
                      tasks_path(
                        @page + 1,
                        @collapsed,
                        @search,
                        conv_filter(assigns)
                      )
                  }
                  label={pager_label("Next page, older tasks", @pager_tones.after)}
                  tone={@pager_tones.after}
                >
                  Next <.icon name="hero-chevron-right-mini" class="size-4" />
                </.page_link>
              </nav>
            </div>
          </section>
        </aside>
      </div>
      <.image_viewer />
      <.markdown_viewer />
    </Layouts.app>
    """
  end

  # The stash button and the list of drafts. Two buttons are drawn in one
  # place and the user sees at most one. While the box has text it is the
  # one that stashes it. While the box is empty it is the one that opens
  # the list, and with nothing stashed there is none. Which it is depends
  # on the box, and only the browser knows what the box holds, so app.css
  # makes the choice from the `has-text` class the Composer hook keeps on
  # the box. Both show how many drafts are stashed.
  #
  # The list sits over the end of the conversation, as wide as the form on
  # a phone. A draft is a button that takes it back; the browser sends the
  # request, because it has to say that the box is empty. Deleting takes
  # two presses, on a small button apart from the draft.
  # The line above the message box while the next message is a reply:
  # which message it answers, and a button that makes it an ordinary
  # message again. Escape in the box does the same (the ReplyLine hook).
  attr :reply, :map, required: true

  defp reply_line(assigns) do
    ~H"""
    <div
      id="message-reply"
      phx-hook="ReplyLine"
      data-cancel="message-reply-cancel"
      class="flex min-w-0 basis-full items-center gap-1.5 pl-2 text-xs text-ink-muted"
    >
      <.icon name="hero-arrow-uturn-left-micro" class="size-3.5 shrink-0" />
      <p id="message-reply-text" role="status" class="min-w-0 flex-1 truncate">
        Replying to: <span class="text-ink">{Replies.snippet(@reply.quote)}</span>
      </p>
      <button
        type="button"
        id="message-reply-cancel"
        phx-click={JS.push("cancel_reply") |> JS.focus(to: "#message-body")}
        aria-label="Cancel reply"
        title="Cancel reply (Esc)"
        class={[
          "grid size-6 shrink-0 cursor-pointer place-items-center rounded-full text-ink-muted transition",
          "hover:bg-fill hover:text-ink focus-visible:outline-2 focus-visible:outline-primary",
          "pointer-coarse:-my-2.5 pointer-coarse:size-11"
        ]}
      >
        <.icon name="hero-x-mark-micro" class="size-3.5" />
      </button>
    </div>
    """
  end

  attr :drafts, :list, required: true
  attr :open?, :boolean, required: true
  attr :to_delete, :string, default: nil

  defp drafts(assigns) do
    assigns = assign(assigns, :count, length(assigns.drafts))

    ~H"""
    <div
      id="drafts"
      data-empty={@count == 0}
      class="my-1 me-1 size-8 shrink-0 pointer-coarse:my-0 pointer-coarse:size-11 pointer-coarse:max-sm:me-0"
      phx-click-away={@open? && "close_drafts"}
    >
      <button
        type="button"
        id="draft-stash"
        data-stash
        aria-label={if(@count == 0, do: "Stash draft", else: "Stash draft, #{@count} stashed")}
        aria-keyshortcuts="Control+S Meta+S"
        title="Stash draft (Ctrl+S)"
        class={draft_button_class()}
      >
        <.archive_box_plus_icon class="size-5" />
        <span :if={@count > 0} id="draft-stash-count" aria-hidden="true" class={draft_count_class()}>
          {@count}
        </span>
      </button>
      <button
        :if={@count > 0}
        type="button"
        id="drafts-open"
        data-restore
        phx-click="toggle_drafts"
        aria-label={"Restore a draft, #{@count} stashed"}
        aria-expanded={to_string(@open?)}
        aria-controls="drafts-list"
        title="Restore a stashed draft"
        class={draft_button_class()}
      >
        <.icon name="hero-archive-box-solid" class="size-5" />
        <span id="drafts-count" aria-hidden="true" class={draft_count_class()}>
          {@count}
        </span>
      </button>
      <div
        :if={@open?}
        id="drafts-list"
        role="group"
        aria-label="Stashed drafts"
        phx-window-keydown="close_drafts"
        phx-key="escape"
        phx-mounted={JS.focus_first()}
        class="glass glass-menu absolute inset-x-0 bottom-full z-20 mb-2 rounded-2xl sm:left-auto sm:w-96"
      >
        <%!-- The list scrolls inside the glass, so the glass keeps its edge. --%>
        <div class="max-h-[min(24rem,50dvh)] overflow-y-auto overscroll-contain p-1.5">
          <h2 class="px-2 pb-1 pt-1.5 text-xs font-bold uppercase tracking-wider text-ink-muted">
            Stashed drafts
          </h2>
          <ul class="space-y-0.5">
            <li
              :for={draft <- @drafts}
              id={"draft-#{draft.id}"}
              class="flex items-center gap-1 rounded-xl pr-1 transition-colors hover:bg-fill focus-within:bg-fill"
            >
              <%!-- The text stays on one line with its tags: the preview keeps
            its line breaks, so a line break here would show. --%>
              <button
                type="button"
                id={"draft-#{draft.id}-take"}
                phx-click={
                  JS.dispatch("joseph:take-draft", to: "#message-body", detail: %{id: draft.id})
                }
                title="Put this draft back in the message box"
                class="min-w-0 flex-1 cursor-pointer rounded-xl px-2.5 py-2 text-left focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
              >
                <span
                  class="line-clamp-2 whitespace-pre-line break-words text-sm leading-snug"
                  phx-no-format
                >{preview(draft.body)}</span>
                <.clock
                  id={"draft-#{draft.id}-at"}
                  at={draft.inserted_at}
                  class="mt-0.5 block text-[10px] text-ink-muted"
                />
              </button>
              <%= if @to_delete == draft.id do %>
                <button
                  type="button"
                  id={"draft-#{draft.id}-delete-confirm"}
                  phx-click="delete_draft"
                  phx-value-id={draft.id}
                  phx-mounted={JS.focus()}
                  class="glass-btn glass-btn-danger min-h-8 shrink-0 px-2.5 text-xs"
                >
                  Delete
                </button>
                <button
                  type="button"
                  id={"draft-#{draft.id}-delete-cancel"}
                  phx-click="keep_draft"
                  class="glass-btn min-h-8 shrink-0 px-2.5 text-xs"
                >
                  Keep
                </button>
              <% else %>
                <button
                  type="button"
                  id={"draft-#{draft.id}-delete"}
                  phx-click="ask_delete_draft"
                  phx-value-id={draft.id}
                  aria-label="Delete this draft"
                  title="Delete this draft"
                  class="grid size-8 shrink-0 cursor-pointer place-items-center rounded-full text-ink-faint transition hover:bg-error/10 hover:text-error focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-primary"
                >
                  <.icon name="hero-trash-mini" class="size-4" />
                </button>
              <% end %>
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  # The topic picker's button, in the conversation's toolbar just before the
  # status: the topic in view, or All topics, and in a topic view a dot
  # while messages that came meanwhile in other topics, or in none yet,
  # are unseen. While a task filters the conversation it
  # says so, since the two filters are one or the other. It is the one
  # control at every width: the multiple-tags icon with "All topics", and
  # the solid tag with the topic's name, both truncated, with a tooltip. The list it opens has All topics to clear
  # the filter.
  attr :topic, :map, default: nil
  attr :task, :map, default: nil
  attr :unseen?, :boolean, default: false

  defp topic_button(assigns) do
    assigns =
      assign(assigns,
        text: topic_button_text(assigns.topic, assigns.task),
        filtered?: assigns.topic != nil or assigns.task != nil
      )

    ~H"""
    <button
      type="button"
      id="topic-picker-toggle"
      aria-haspopup="listbox"
      aria-controls="topic-picker"
      aria-expanded="false"
      aria-label={topic_button_label(@text, @topic != nil and @unseen?)}
      title={@text}
      phx-click={toggle_topics()}
      class={[
        "glass-btn glass-btn-quiet relative mr-1 inline-flex min-h-9 min-w-0 max-w-[9rem] shrink-0 items-center gap-1 rounded-full px-2.5 text-xs font-medium sm:max-w-[16rem]",
        @filtered? && "text-primary"
      ]}
    >
      <%!-- The tag of a topic in view is in the topic's colour. --%>
      <span
        id="topic-picker-icon"
        class="relative inline-flex shrink-0"
        style={@topic && @topic[:colour] && "color: #{topic_colour(@topic.colour)}"}
      >
        <.icon name={if(@filtered?, do: "hero-tag-solid", else: "app-tags")} class="size-4" />
        <%!-- On the tag itself: unseen messages in other topics. --%>
        <span
          :if={@topic && @unseen?}
          id="topic-picker-unseen"
          aria-hidden="true"
          class="topic-unseen-dot absolute -right-1 -top-1 size-2.5 rounded-full"
        />
      </span>
      <span id="topic-picker-current" class="truncate">
        {@text}
      </span>
    </button>
    """
  end

  defp topic_button_text(%{name: name}, _task), do: name
  defp topic_button_text(nil, %{name: name}), do: "Task: #{name}"
  defp topic_button_text(nil, nil), do: "All topics"

  defp topic_button_label(text, true),
    do: "Topic: #{text}, new messages in other topics. Choose a topic"

  defp topic_button_label(text, _unseen?), do: "Topic: #{text}. Choose a topic"

  # The list the button opens: All topics, then this conversation's topics,
  # the most recently used first, with their counts and a dot on one that
  # has news. It is fixed to the page outside the toolbar, whose glass
  # would cut it off, and the TopicPicker hook drops it down under the
  # button at every width, phones included. The JS commands that open and close it are kept by LiveView across
  # redraws, so a count that changes does not close it.
  attr :topic, :map, default: nil
  attr :task, :map, default: nil
  attr :topics, :list, required: true
  attr :unread, :any, required: true
  attr :all_path, :string, required: true
  attr :topic_path, :any, required: true

  defp topic_panel(assigns) do
    ~H"""
    <div
      id="topic-picker-panel"
      phx-hook="TopicPicker"
      data-anchor="topic-picker-toggle"
      class="topic-picker glass glass-sheet z-50 hidden flex-col overflow-hidden rounded-2xl"
    >
      <p
        id="topic-picker-title"
        class="shrink-0 px-4 pb-1 pt-3 text-xs font-semibold text-ink-muted"
      >
        Topics in this conversation
      </p>
      <ul
        id="topic-picker"
        role="listbox"
        aria-labelledby="topic-picker-title"
        class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-1.5 pb-1.5"
      >
        <li role="none">
          <.link
            id="topic-option-all"
            role="option"
            aria-selected={to_string(@topic == nil and @task == nil)}
            patch={@all_path}
            phx-click={close_topics()}
            class="topic-option"
          >
            <.icon name="app-tags" class="size-4 shrink-0 text-ink-faint" />
            <span class="flex-1 truncate">{if(@task,
              do: "All topics (clear the task)",
              else: "All topics"
            )}</span>
          </.link>
        </li>
        <li :for={topic <- @topics} role="none">
          <.link
            id={"topic-option-#{topic.id}"}
            role="option"
            aria-selected={to_string(@topic != nil and @topic.id == topic.id)}
            patch={@topic_path.(topic.id)}
            phx-click={close_topics()}
            class="topic-option"
          >
            <span
              class={[
                "size-2 shrink-0 rounded-full",
                if(MapSet.member?(@unread, topic.id), do: "bg-primary", else: "bg-transparent")
              ]}
              id={"topic-option-#{topic.id}-news"}
              data-news={to_string(MapSet.member?(@unread, topic.id))}
              aria-hidden="true"
            />
            <span
              id={"topic-option-#{topic.id}-colour"}
              class="topic-dot"
              style={topic_bar_style(topic.colour)}
              aria-hidden="true"
            />
            <span class="flex-1 truncate">{topic.name}</span>
            <span class="text-[11px] tabular-nums text-ink-muted">
              <span class="sr-only">{if(MapSet.member?(@unread, topic.id), do: "new messages, ")}</span>{topic.count}<span class="sr-only">{if(
                topic.count == 1,
                do: "message",
                else: "messages"
              )}</span>
            </span>
          </.link>
        </li>
      </ul>
      <p :if={@topics == []} id="topic-picker-empty" class="px-4 pb-3 text-xs text-ink-muted">
        No topics yet. Joseph files each message under one as the conversation goes on.
      </p>
    </div>
    """
  end

  defp toggle_topics do
    %JS{}
    |> JS.toggle_class("hidden", to: "#topic-picker-panel")
    |> JS.toggle_class("flex", to: "#topic-picker-panel")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#topic-picker-toggle")
    |> JS.dispatch("joseph:topics-toggled", to: "#topic-picker-panel")
  end

  # Closes the list once an option is chosen and gives the focus back to
  # the button. Escape and a click outside are the TopicPicker hook's.
  defp close_topics do
    %JS{}
    |> JS.add_class("hidden", to: "#topic-picker-panel")
    |> JS.remove_class("flex", to: "#topic-picker-panel")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#topic-picker-toggle")
    |> JS.focus(to: "#topic-picker-toggle")
  end

  # The bar above a filtered conversation: the task's name, with its
  # topic's colour on the edge, the way to its session, and the control that shows the whole
  # conversation again, with the count of messages that came meanwhile
  # about other things. Clearing puts the focus on the messages, since the
  # control itself goes.
  attr :filter, :map, required: true
  attr :hidden_count, :integer, required: true
  attr :clear_path, :string, required: true

  defp conversation_filter(assigns) do
    ~H"""
    <div
      id="conversation-filter"
      data-task={@filter.id}
      data-colour={Topics.colour(@filter.topics)}
      title={topic_title(@filter.topics)}
      style={topic_bar_style(Topics.colour(@filter.topics))}
      class="topic-bar glass flex min-h-12 items-center gap-1 rounded-2xl py-1 pl-4.5 pr-2"
    >
      <.icon name="hero-funnel-mini" class="size-4 shrink-0 text-primary" />
      <p class="min-w-0 flex-1 truncate pl-1 text-xs">
        <span class="text-ink-muted">Only messages about</span>
        <span id="conversation-filter-name" class="font-semibold">{@filter.name}</span>
      </p>
      <.link
        id="conversation-filter-session"
        navigate={~p"/sessions/#{@filter.id}"}
        aria-label="Open session"
        title="Open session"
        class={[header_button_class(), "max-sm:size-11"]}
      >
        <.icon name="hero-command-line-mini" class="size-5 sm:size-4" />
        <span class="hidden sm:inline">Open session</span>
      </.link>
      <.link
        id="conversation-filter-clear"
        patch={@clear_path}
        phx-click={JS.focus(to: "#messages")}
        aria-label={clear_label(@hidden_count)}
        title={clear_label(@hidden_count)}
        class={[header_button_class(), "relative max-sm:size-11"]}
      >
        <.icon name="hero-x-mark-mini" class="size-5 sm:size-4" />
        <span class="hidden sm:inline">Show all</span>
        <span
          :if={@hidden_count > 0}
          id="conversation-filter-hidden"
          aria-hidden="true"
          class="absolute -right-0.5 -top-0.5 grid h-4 min-w-4 place-items-center rounded-full bg-primary px-1 text-[10px] font-semibold tabular-nums text-primary-content sm:static sm:ml-0.5"
        >
          {@hidden_count}
        </span>
      </.link>
    </div>
    """
  end

  defp clear_label(0), do: "Show the whole conversation"
  defp clear_label(1), do: "Show the whole conversation, 1 new message about other things"

  defp clear_label(count),
    do: "Show the whole conversation, #{count} new messages about other things"

  # One task in the list. A click on the card filters the conversation by
  # the task, or clears the filter when it is the filter already. The
  # session page and the pull request are links of their own beside it, and
  # so is the button that archives a finished task or unarchives one.
  attr :id, :string, required: true
  attr :task, :map, required: true

  defp task_card(assigns) do
    assigns = assign(assigns, :action, archive_action(assigns.task.session))

    ~H"""
    <div
      id={@id}
      data-task-card
      data-group={Sessions.group(@task.session)}
      data-colour={@task.colour}
      title={topic_title(@task.topics)}
      style={topic_bar_style(@task.colour)}
      class="topic-bar glass glass-card group grid grid-cols-[minmax(0,1fr)_auto]"
    >
      <.link
        id={"#{@id}-link"}
        patch={@task.filter_path}
        phx-click={JS.dispatch("joseph:task-filtered")}
        aria-current={@task.active? && "true"}
        class="block min-w-0 rounded-2xl py-3 pl-4.5 pr-3 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
      >
        <span class="sr-only">
          {if @task.active?,
            do: "Showing Joseph's messages about",
            else: "Show Joseph's messages about"}
        </span>
        <%!-- The speech bubbles mark the card as the way to Joseph's
        messages about the task, and the funnel shows they are filtered.
        A task whose project has an icon shows that in place of the
        bubbles. A long name takes two lines, and the status goes below it
        when the card is too narrow for both. --%>
        <div class="flex flex-wrap items-start gap-x-2 gap-y-1">
          <.workspace_icon
            :if={!@task.active?}
            id={"#{@id}-icon"}
            src={@task.icon}
            fallback="hero-chat-bubble-left-right-mini"
            class="mt-0.5 size-4 text-ink-faint transition group-hover:text-primary"
          />
          <.icon
            :if={@task.active?}
            name="hero-funnel-mini"
            class="mt-0.5 size-4 shrink-0 text-primary"
          />
          <p class="line-clamp-2 min-w-0 flex-[1_1_9rem] text-sm font-semibold break-words">
            {@task.session.name || "Untitled task"}
          </p>
          <.status
            status={@task.session.status}
            attention={@task.session.attention}
            wait_for={@task.session.wait_for}
          />
        </div>
        <%!-- The topics, which say what the edge's colour is. --%>
        <p
          :if={@task.colour}
          id={"#{@id}-topics"}
          class="mt-1.5 flex min-w-0 flex-wrap items-center gap-x-2.5 text-xs font-medium text-ink-muted"
        >
          <span class="sr-only">Topics:</span>
          <.topic_tag :for={topic <- @task.topics} topic={topic} />
        </p>
        <p class="mt-1.5 flex items-center gap-1.5 truncate text-xs text-ink-muted">
          <.icon name="hero-folder-mini" class="size-3.5 shrink-0" />
          <span class="truncate">{@task.workspace || "no workspace"}</span>
          <%!-- How long the task has run or took, then when it started. A
          task that has not started says so and shows when it was created.
          The words for a screen reader say which time is which. --%>
          <span id={"#{@id}-times"} class="ml-auto flex shrink-0 items-center gap-1.5">
            <%= cond do %>
              <% @task.session.started_at -> %>
                <span class="sr-only">
                  {if @task.session.ended_at, do: "Took", else: "Running for"}
                </span>
                <.elapsed
                  id={"#{@id}-elapsed"}
                  from={@task.session.started_at}
                  to={@task.session.ended_at}
                  class="font-semibold text-ink"
                />
                <span aria-hidden="true">·</span>
                <span class="sr-only">started</span>
              <% @task.session.ended_at -> %>
                <span class="sr-only">Never started, created</span>
              <% true -> %>
                <span id={"#{@id}-waiting"}>waiting to start</span>
                <span aria-hidden="true">·</span>
                <span class="sr-only">created</span>
            <% end %>
            <.clock id={"#{@id}-at"} at={@task.session.started_at || @task.session.created_at} />
          </span>
        </p>
        <%!-- The short label, with the full one in its title. The line
        wraps: cut short, it lost the effort, which comes last. --%>
        <p
          :if={@task.session.harness}
          id={"#{@id}-settings"}
          title={settings_label(@task.session)}
          class="mt-1 flex items-start gap-1.5 text-xs text-ink-muted"
        >
          <.icon name="hero-cpu-chip-mini" class="mt-px size-3.5 shrink-0" />
          <span class="min-w-0 break-words">{short_settings_label(@task.session)}</span>
        </p>
        <.reset_wait
          id={"#{@id}-reset-wait"}
          session={@task.session}
          class="mt-1 text-xs text-ink-muted"
        />
        <.task_wait id={"#{@id}-wait"} wait={@task.wait} class="mt-1 text-xs text-ink-muted" />
        <%!-- An archived task's files are kept for a while, and then go. --%>
        <p
          :if={@task.files}
          id={"#{@id}-files"}
          class="mt-1 flex items-center gap-1.5 text-xs text-ink-muted"
        >
          <.icon name="hero-trash-mini" class="size-3.5 shrink-0" />
          <%= case @task.files do %>
            <% {:kept, due} -> %>
              <span>Files kept until <.clock id={"#{@id}-files-due"} at={due} /></span>
            <% {:kept_unless_low, due} -> %>
              <span>
                Files kept until <.clock id={"#{@id}-files-due"} at={due} />
                unless disk space runs low
              </span>
            <% :removing -> %>
              <span>Files being removed</span>
            <% :removed -> %>
              <span>Files removed</span>
            <% :shared -> %>
              <span>Files kept while another task uses them</span>
            <% :left -> %>
              <span>Files not removed yet</span>
          <% end %>
        </p>
        <%!-- What the worker last said of its progress, while the task is open. --%>
        <.progress_note :if={@task.note} id={"#{@id}-note"} note={@task.note} clamp class="mt-1" />
        <%!-- A task in a turn that has said nothing of its progress for a while. --%>
        <.no_note_line
          :if={@task.quiet_since && no_note_after()}
          id={"#{@id}-no-note"}
          since={@task.quiet_since}
          show_after={no_note_after()}
          class="mt-1"
        />
      </.link>
      <%!-- A column of its own, past a rule, so a tap on the card does not
      reach it by mistake. A finished task has a button below the link
      that archives it, and an archived one a button that takes it back
      out; neither asks first, since each undoes the other. --%>
      <div class="flex shrink-0 flex-col border-l border-rim">
        <.link
          id={"#{@id}-session"}
          navigate={~p"/sessions/#{@task.session.id}"}
          aria-label="Open session"
          title="Open session"
          class={[
            "grid min-h-11 w-11 flex-1 place-items-center rounded-tr-2xl text-ink-faint transition hover:bg-fill hover:text-primary",
            "focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary",
            (!@task.session.pr_url and !@action) && "rounded-br-2xl"
          ]}
        >
          <.icon name="hero-command-line-mini" class="size-5" />
        </.link>
        <button
          :if={@action}
          id={"#{@id}-#{@action}"}
          type="button"
          phx-click={
            JS.dispatch("joseph:card-action")
            |> JS.push(@action, value: %{id: @task.session.id})
          }
          aria-label={archive_label(@action, @task.session)}
          title={if @action == "archive", do: "Archive task", else: "Unarchive task"}
          class={[
            "grid min-h-11 w-11 flex-1 cursor-pointer place-items-center border-t border-rim text-ink-faint transition hover:bg-fill hover:text-primary active:scale-95",
            "focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary",
            !@task.session.pr_url && "rounded-br-2xl"
          ]}
        >
          <.icon
            name={
              if @action == "archive",
                do: "hero-archive-box-arrow-down-mini",
                else: "hero-arrow-uturn-left-mini"
            }
            class="size-5"
          />
        </button>
      </div>
      <p :if={@task.session.pr_url} class="col-span-2 flex border-t border-rim py-2 pl-4.5 pr-3">
        <.pr_link id={"#{@id}-pr"} url={@task.session.pr_url} />
      </p>
    </div>
    """
  end

  # How long a tap on the button that just took the place of the one
  # pressed is ignored. Tests set it to 0 unless they test it. When the
  # card left the list, as an archived one does unless archived tasks are
  # shown, the next card moves up under the finger, and a tap on its
  # archive button is ignored for as long. An answered question's row
  # leaves the "Needs you" list in the same way (`react`).
  defp bounced?({id, done, at, _left?}, id, action) when done != action, do: recent?(at)
  defp bounced?({_id, "archive", at, true}, _other, "archive"), do: recent?(at)
  defp bounced?(_last, _id, _action), do: false

  defp recent?(nil), do: false

  defp recent?(at),
    do:
      System.monotonic_time(:millisecond) - at <
        Application.get_env(:joseph, :card_action_bounce_ms, 1_000)

  # Sends the user's choice for a message, from its row in the list
  # or from the conversation.
  defp react(socket, message, emoji, params) do
    listed? = is_binary(params["session"])

    asked_in =
      case params["session"] do
        nil -> socket.assigns.coordinator
        id when is_binary(id) -> Sessions.get_session(id)
        _other -> nil
      end

    answer =
      with %Session{kind: "coordinator"} <- asked_in,
           {seq, ""} <- Integer.parse(message),
           {:ok, _input} <-
             Reactions.choose(asked_in, seq, emoji, %{
               device: socket.assigns.current_device.id,
               decision: params["decision"]
             }) do
        {:ok, seq}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :not_offered}
      end

    case answer do
      {:ok, seq} when listed? ->
        {:noreply,
         assign(socket, :task_action_status, NeedsComponents.answered(asked_in.id, seq))}

      {:ok, _seq} ->
        {:noreply, socket}

      # The buttons are drawn again, so that the next press is about the
      # question as it is now.
      {:error, reason} ->
        socket = put_flash(socket, :error, Reactions.explain(reason))

        case Integer.parse(message) do
          {seq, ""} when not listed? -> {:noreply, show_question(socket, seq)}
          _ -> {:noreply, socket |> NeedsComponents.load() |> count_waiting()}
        end
    end
  end

  defp card_action(socket, action, id, meta) do
    result =
      case Sessions.get_session(id) do
        %Session{kind: kind} when kind != "coordinator" ->
          try do
            if action == "archive",
              do: Sessions.archive(id, meta),
              else: Sessions.unarchive(id, meta)
          catch
            :exit, _reason -> {:error, :unavailable}
          end

        _ ->
          {:error, :not_found}
      end

    case result do
      {:ok, session} ->
        name = session.name || "Untitled task"
        done = if action == "archive", do: "Archived", else: "Unarchived"

        socket
        |> task_event(%{
          type: "status_changed",
          session_id: id,
          payload: %{from: if(action == "unarchive", do: "archived"), to: session.status}
        })
        |> note_card_left(session)
        |> assign(:task_action_status, "#{done} #{name}.")
        |> push_event("tasks:acted", %{
          card: "task-" <> id,
          button: archive_action(session)
        })

      {:error, reason} ->
        put_flash(socket, :error, archive_failure(action, reason))
    end
  end

  defp note_card_left(%{assigns: %{last_card_action: {id, action, at, _}}} = socket, session) do
    assign(socket, :last_card_action, {id, action, at, not listed?(socket, session)})
  end

  defp note_card_left(socket, _session), do: socket

  # What the button under a card's session link does: a finished task can
  # be archived, and an archived one taken back out. Others have none.
  defp archive_action(%Session{status: status}) when status in ~w(completed failed cancelled),
    do: "archive"

  defp archive_action(%Session{status: "archived"}), do: "unarchive"
  defp archive_action(_session), do: nil

  defp archive_label("archive", session), do: "Archive task #{session.name || "Untitled task"}"

  defp archive_label("unarchive", session),
    do: "Unarchive task #{session.name || "Untitled task"}"

  # A control that turns the page, or its greyed twin when there is no
  # page that way.
  attr :id, :string, required: true
  attr :to, :any, required: true
  attr :label, :string, required: true
  attr :tone, :atom, default: nil
  attr :dot, :atom, values: [:before, :after], default: :before
  slot :inner_block, required: true

  defp page_link(assigns) do
    ~H"""
    <.link
      :if={@to}
      id={@id}
      patch={@to}
      aria-label={@label}
      title={@label}
      data-tone={@tone}
      class="pager-btn glass-btn min-h-11 min-w-24 gap-1 text-xs"
    >
      <span :if={@tone && @dot == :before} class="pager-dot" aria-hidden="true"></span>
      {render_slot(@inner_block)}
      <span :if={@tone && @dot == :after} class="pager-dot" aria-hidden="true"></span>
    </.link>
    <span
      :if={!@to}
      id={@id}
      aria-disabled="true"
      class="glass-btn min-h-11 min-w-24 cursor-default gap-1 text-xs opacity-45 hover:bg-fill active:scale-100"
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  @impl true
  # The browser sends the text of the box and clears it once it has the
  # answer, so the text is in the database before it leaves the box.
  # A group of tasks is opened or closed by its header. The choice is in the
  # address alone (`tasks_path/4`), so it is the device's, and the list
  # starts again at its first page.
  def handle_event("toggle_group", %{"group" => name}, socket) do
    case Map.fetch(@group_names, name) do
      {:ok, group} ->
        collapsed =
          if MapSet.member?(socket.assigns.collapsed, group),
            do: MapSet.delete(socket.assigns.collapsed, group),
            else: MapSet.put(socket.assigns.collapsed, group)

        {:noreply,
         push_patch(socket,
           to: tasks_path(1, collapsed, socket.assigns.search, conv_filter(socket.assigns))
         )}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("stash_draft", %{"body" => body}, socket) when is_binary(body) do
    case Drafts.stash(body, socket.assigns.current_device.id) do
      {:ok, _draft} ->
        {:reply, %{ok: true}, load_drafts(socket, "Draft stashed.")}

      {:error, :empty} ->
        {:reply, %{ok: false}, socket}

      {:error, :too_long} ->
        {:reply, %{ok: false}, put_flash(socket, :error, "Not stashed: the draft is too long.")}
    end
  end

  # A draft is only handed back to an empty box, and the browser says
  # whether its box is empty. If it does not say so, the draft stays in the
  # list and the list closes, so nothing that was typed is written over.
  def handle_event("take_draft", %{"id" => id, "empty" => true}, socket) do
    case Drafts.take(id) do
      {:ok, body} ->
        socket = socket |> assign(:drafts_open?, false) |> load_drafts("Draft restored.")
        {:reply, %{body: body}, socket}

      {:error, :not_found} ->
        socket = put_flash(socket, :error, "That draft is no longer there.")
        {:reply, %{body: nil}, load_drafts(socket)}
    end
  end

  def handle_event("take_draft", _params, socket) do
    {:reply, %{body: nil},
     socket |> assign(:drafts_open?, false) |> assign(:draft_to_delete, nil)}
  end

  def handle_event("toggle_drafts", _params, socket) do
    socket =
      socket
      |> assign(:drafts_open?, not socket.assigns.drafts_open?)
      |> assign(:draft_to_delete, nil)

    {:noreply, socket}
  end

  # Escape gives the focus back to the button that opened the list. A click
  # elsewhere has put the focus where the user wants it.
  def handle_event("close_drafts", params, socket) do
    socket =
      if socket.assigns.drafts_open? and params["key"],
        do: push_event(socket, "composer:focus", %{to: "#drafts-open"}),
        else: socket

    {:noreply, socket |> assign(:drafts_open?, false) |> assign(:draft_to_delete, nil)}
  end

  def handle_event("ask_delete_draft", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :draft_to_delete, id)}

  def handle_event("keep_draft", _params, socket) do
    socket =
      socket
      |> push_event("composer:focus", %{to: "#draft-#{socket.assigns.draft_to_delete}-delete"})
      |> assign(:draft_to_delete, nil)

    {:noreply, socket}
  end

  # Only the draft that was asked about is deleted, so one press never
  # deletes anything.
  def handle_event("delete_draft", %{"id" => id}, socket) do
    if socket.assigns.draft_to_delete == id do
      :ok = Drafts.delete(id)

      socket =
        socket
        |> load_drafts("Draft deleted.")
        |> push_event("composer:focus", %{to: "#drafts-list button"})

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("send", %{"message" => %{"body" => body} = message}, socket) do
    # A browser may send a line break as a carriage return and a line feed.
    # The line breaks inside the message are kept. White space around it is
    # dropped, and white space alone is not a message, unless files are
    # attached to it.
    text = body |> String.replace("\r\n", "\n") |> String.trim()

    cond do
      text == "" and not AttachmentUploads.pending?(socket) ->
        {:noreply, socket}

      # Words the phone's assistant gesture is sending go only with proof
      # that the phone is unlocked, where its app can give one.
      reason = gesture_refusal(message["assist"], text, socket) ->
        Logger.warning(
          "Assistant gesture: a send from device #{socket.assigns.current_device.id} " <>
            "was refused (#{reason})"
        )

        # Nothing was sent, and the box keeps the words.
        {:noreply, put_flash(socket, :error, not_sent(reason))}

      true ->
        deliver_message(message, text, socket)
    end
  end

  # The Reply button on a message of Joseph's: the next message replies to
  # it. Only a message of Joseph's in the conversation in use can be
  # replied to.
  # A row of the "Needs you" list names the conversation its question is
  # in (`session`), which may be one that has ended.
  def handle_event("reply", %{"seq" => seq} = params, socket) do
    seq =
      case seq do
        seq when is_integer(seq) -> seq
        seq when is_binary(seq) -> with {number, ""} <- Integer.parse(seq), do: number
        _other -> nil
      end

    # The reply keeps the conversation its message is in, so that it is
    # still a reply to that message if the conversation is reset before
    # it is sent.
    with %Session{id: id} <- socket.assigns.coordinator,
         session = if(is_binary(params["session"]), do: params["session"], else: id),
         {:ok, reply} <- Replies.resolve(id, %{session: session, message: seq}) do
      {:noreply, assign(socket, :reply_to, Map.put(reply, :session, session))}
    else
      _ -> {:noreply, put_flash(socket, :error, "That message cannot be replied to.")}
    end
  end

  def handle_event("cancel_reply", _params, socket),
    do: {:noreply, assign(socket, :reply_to, nil)}

  # The page of messages before the first on the page: the line at the
  # head of the list, pressed by the reader or by ScrollBottom as the
  # reader nears it. A press of the reader's own is told to a screen
  # reader, which a scroll is not, since it would speak again and again.
  def handle_event("earlier", params, socket) do
    socket = load_earlier(socket, &Enum.split(&1, @page_size))

    socket =
      if params["by"] == "button",
        do: assign(socket, :filter_status, earlier_status(socket.assigns)),
        else: socket

    {:noreply, socket}
  end

  # A reply's quote leads to a message that is not on the page
  # (`assets/js/reply.js`). If the filter shows it, the messages back to it
  # are loaded, with a few before it. The page is told either way, and
  # goes to the message or, when it is not to be had here, follows the
  # quote's link to the History page.
  def handle_event("show_message", %{"seq" => seq}, socket) when is_integer(seq) do
    shown? = MapSet.member?(socket.assigns.shown_ids, seq)

    socket =
      if shown? and not on_page?(socket.assigns, seq),
        do: load_earlier(socket, &lead_to(&1, seq)),
        else: socket

    {:noreply, push_event(socket, "messages:show", %{seq: seq, shown: shown?})}
  end

  def handle_event("show_message", _params, socket), do: {:noreply, socket}

  # The buttons on a finished or archived task's card. The card is put
  # right here, with what the session broadcasts doing the same again
  # later, so that the focus can move once the page shows the change. A
  # second tap that lands on the button that took the first one's place
  # within a moment is taken as part of the first, not as an undo.
  def handle_event(action, %{"id" => id}, socket)
      when action in ["archive", "unarchive"] and is_binary(id) do
    if bounced?(socket.assigns.last_card_action, id, action) do
      {:noreply, socket}
    else
      device = socket.assigns.current_device.id
      meta = %{sender: "user", device: device, idempotency_key: "#{action}:#{id}"}

      socket =
        socket
        |> assign(:last_card_action, {id, action, System.monotonic_time(:millisecond), false})
        |> card_action(action, id, meta)

      {:noreply, socket}
    end
  end

  def handle_event(action, _params, socket) when action in ["archive", "unarchive"],
    do: {:noreply, put_flash(socket, :error, archive_failure(action, :not_found))}

  # The search box sends its text a moment after the typing stops. A new
  # search starts at the first page, and replaces the address rather than
  # adding to the history, so the back button does not step through it.
  def handle_event("search", %{"search" => %{"text" => text}}, socket) do
    search = search_text(text)
    socket = assign(socket, :search_open?, true)

    if search == socket.assigns.search,
      do: {:noreply, socket},
      else:
        {:noreply,
         push_patch(socket,
           to:
             tasks_path(
               1,
               socket.assigns.collapsed,
               search,
               conv_filter(socket.assigns)
             ),
           replace: true
         )}
  end

  def handle_event("open_search", _params, socket),
    do: {:noreply, assign(socket, :search_open?, true)}

  # Closing the search shows the whole list again, from its first page.
  def handle_event("close_search", _params, socket) do
    socket = assign(socket, :search_open?, false)

    if socket.assigns.search == "",
      do: {:noreply, socket},
      else:
        {:noreply,
         push_patch(socket,
           to:
             tasks_path(
               1,
               socket.assigns.collapsed,
               "",
               conv_filter(socket.assigns)
             ),
           replace: true
         )}
  end

  # The user answers one of Joseph's messages with an emoji it offers. The
  # choice is checked against the message itself, so a request made by
  # hand cannot send an emoji that was not offered, or a second answer.
  # A button in a row of the "Needs you" list names the conversation its
  # message is in (`session`), which may be one that has ended. The row
  # goes with the event the answer writes, and the rows under it move up.
  # The page keeps a tap meant for the row that went from answering the
  # one that took its place (assets/js/tap_guard.js).
  def handle_event("react", %{"message" => message, "emoji" => emoji} = params, socket)
      when is_binary(message) and is_binary(emoji) do
    react(socket, message, emoji, params)
  end

  def handle_event("react", _params, socket),
    do: {:noreply, put_flash(socket, :error, Reactions.explain(:not_offered))}

  def handle_event("toggle_need", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, NeedsComponents.toggle(socket, id)}

  def handle_event("toggle_needs", _params, socket),
    do: {:noreply, NeedsComponents.collapse(socket)}

  def handle_event("toggle_later", _params, socket),
    do: {:noreply, update(socket, :needs_later_open, &(not &1))}

  # What the user typed in a row, and the buttons that ask for something
  # (`JosephWeb.NeedsActions`).
  def handle_event("need_reply", params, socket),
    do:
      {:noreply,
       socket |> NeedsActions.reply(params) |> NeedsComponents.load() |> count_waiting()}

  def handle_event("need_action", params, socket),
    do:
      {:noreply, socket |> NeedsActions.act(params) |> NeedsComponents.load() |> count_waiting()}

  # Which of the drafts a page kept for its rows were sent after all.
  def handle_event("need_drafts", params, socket),
    do: {:reply, %{taken: NeedsActions.sent(params["keys"])}, socket}

  # The condition of a row in Later has come about, the user says.
  def handle_event("need_now", %{"id" => id}, socket) do
    case NeedsComponents.now(socket, id) do
      {:ok, title, socket} ->
        status = "#{title} is back in Needs you."
        {:noreply, socket |> count_waiting() |> assign(:task_action_status, status)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("new_conversation", _params, socket) do
    socket =
      case Sessions.answered(fn ->
             Coordinator.restart(%{device: socket.assigns.current_device.id})
           end) do
        {:ok, _session} -> socket
        {:error, reason} -> put_flash(socket, :error, not_started(reason))
      end

    {:noreply, load_coordinator(socket)}
  end

  def handle_event("start_coordinator", _params, socket) do
    socket =
      case Sessions.answered(fn -> Coordinator.ensure_started() end) do
        {:ok, _session} -> socket
        {:error, reason} -> put_flash(socket, :error, not_started(reason))
      end

    {:noreply, load_coordinator(socket)}
  end

  def handle_event(event, params, socket) when event in ["resolve_message", "drop_waiting"] do
    device = socket.assigns.current_device

    result =
      if event == "drop_waiting",
        do: drop_waiting(params, device),
        else: resolve_message(params, device)

    socket =
      case result do
        {:ok, message} -> put_flash(socket, :info, message)
        {:error, message} -> put_flash(socket, :error, message)
      end

    {:noreply, load_held(socket)}
  end

  def handle_event(decision, params, socket) when decision in ["allow", "deny"] do
    socket =
      case answer_permission(decision, params, socket.assigns.current_device) do
        :ok -> socket
        {:error, message} -> put_flash(socket, :error, message)
      end

    {:noreply, load_permissions(socket)}
  end

  # The drafts changed. When this page made the change it has the new list
  # already, and what it says about the change stays as it is.
  @impl true
  def handle_info({:workspace_icon, _kind, _name}, socket) do
    send_update(JosephWeb.WorkspacesComponent, id: "workspaces-menu", icon_changed: true)
    {:noreply, load_tasks(socket, false)}
  end

  def handle_info(:drafts_changed, socket) do
    if Drafts.list() == socket.assigns.drafts,
      do: {:noreply, socket},
      else: {:noreply, load_drafts(socket)}
  end

  # A row moved to Later or back, or a question was closed with no
  # answer: its message in the conversation then says so.
  def handle_info({:needs_changed, closed}, socket) do
    conversation = coordinator_id(socket.assigns.coordinator)
    socket = socket |> NeedsComponents.load() |> count_waiting()

    {:noreply,
     for(
       {^conversation, seq} <- closed,
       reduce: socket,
       do: (s -> show_reaction(s, conversation, {seq, nil}))
     )}
  end

  def handle_info({:session_event, event}, socket) do
    socket =
      socket
      |> coordinator_event(event)
      |> task_event(event)
      |> filter_event(event)
      |> needs_event(event)

    socket =
      if String.starts_with?(event.type, "permission_") or event.type == "status_changed",
        do: load_permissions(socket),
        else: socket

    socket =
      if String.starts_with?(event.type, "input_"), do: load_held(socket), else: socket

    {:noreply, socket}
  end

  # The mark a send of the assistant gesture carries (assets/js/assist.js):
  # "1", or the proof the app gave as JSON. Anything else in the field
  # counts as a mark with no proof. A send with no mark is the user's own.
  # Returns why the send is refused, or nil. The proof is of the words
  # alone, so files do not go with them; the page holds such a send back
  # itself.
  defp gesture_refusal(mark, text, socket) when is_binary(mark) and mark != "" do
    proof =
      case Jason.decode(mark) do
        {:ok, %{} = proof} -> proof
        _ -> nil
      end

    device_id = socket.assigns.current_device.id

    with false <- AttachmentUploads.pending?(socket),
         :ok <- Joseph.Phone.Unlock.check(device_id, text, proof) do
      nil
    else
      true -> :files
      {:error, reason} -> reason
    end
  end

  defp gesture_refusal(_mark, _text, _socket), do: nil

  # The phone may well have shown it was unlocked, only after the server
  # had let go of the nonce: five minutes on, or at a restart.
  defp not_sent(:stale),
    do: "Not sent: that took too long. Your words are still in the box, so you can send them."

  defp not_sent(:files),
    do: "Not sent: files are attached. Send them with your words from the box."

  defp not_sent(_reason),
    do: "Not sent: the phone did not show that it was unlocked. Your words are still in the box."

  # One line for each message the gesture sent: whether it came signed, and
  # what the app said of the lock. The lock's state is the page's word, for
  # the record only, so nothing else reads it. None of the message's words
  # go in the line, or anything else of what the field held.
  defp log_gesture_send(%{"assist" => mark} = message, device_id)
       when is_binary(mark) and mark != "" do
    # A proof has been verified by now, if the device is one that is asked
    # for it.
    signed =
      if match?({:ok, %{}}, Jason.decode(mark)) and
           Joseph.Phone.Unlock.required?(device_id) == true,
         do: "yes",
         else: "no"

    report =
      with lock when is_binary(lock) <- message["assist_lock"],
           {:ok, %{} = report} <- Jason.decode(lock) do
        report
      else
        _ -> %{}
      end

    locked =
      case report["locked"] do
        true -> "yes"
        false -> "no"
        _ -> "unsaid"
      end

    was = if report["was"] in ["open", "locked"], do: report["was"], else: "unsaid"

    Logger.info(
      "Assistant gesture: a send from device #{device_id} was accepted " <>
        "(signed=#{signed} locked_at_gesture=#{locked} unlock_was=#{was})"
    )
  end

  defp log_gesture_send(_message, _device_id), do: :ok

  defp deliver_message(message, text, socket) do
    device = socket.assigns.current_device.id
    reply = socket.assigns.reply_to
    key = message_key(message, reply && reply.message)

    # The message replied to is named with its conversation, which may be
    # an earlier one: a question that is still open, or a message whose
    # conversation was reset while the reply was written.
    reply_to = reply && Map.take(reply, [:session, :message])

    # A message sent while a topic is in view is filed under it, if the
    # topic belongs to the conversation the message goes to.
    send = fn session, attachments ->
      topic =
        with %{id: id} <- socket.assigns.topic,
             %Topics.Topic{name: name} <- Topics.get(session.id, id),
             do: name

      Coordinator.send_message(text, %{
        device: device,
        attachments: attachments,
        topic: topic,
        reply_to: reply_to,
        idempotency_key: key
      })
    end

    # The files are stored for the session the message goes to, which is
    # started first if it has gone.
    delivery =
      case Sessions.answered(fn -> Coordinator.ensure_started() end) do
        {:ok, session} ->
          # Looked at before the files are taken, so that a reply to a
          # question that was settled elsewhere loses nothing.
          if reply_to && Replies.resolve(session.id, reply_to) == :error do
            {:settled, socket}
          else
            AttachmentUploads.deliver(socket, session.id, device, key, fn attachments ->
              Sessions.answered(fn -> send.(session, attachments) end)
            end)
          end

        {:error, :unanswered} ->
          {:held, AttachmentUploads.hold(socket)}

        {:error, reason} ->
          {:failed, put_flash(socket, :error, "Not sent: #{inspect(reason)}")}
      end

    if match?({:sent, _socket}, delivery), do: log_gesture_send(message, device)

    case delivery do
      # Nothing was sent, and the box keeps what was typed.
      {:held, socket} ->
        {:noreply, socket}

      # The message replied to takes no reply any more: a question that
      # has been answered or closed since, or a message of a conversation
      # that has ended. The box keeps what was typed, as a message of its
      # own, and the reader decides whether to send it.
      {:settled, socket} ->
        {:noreply,
         socket
         |> assign(:reply_to, nil)
         |> NeedsComponents.load()
         |> count_waiting()
         |> put_flash(
           :error,
           "Not sent: the message you were replying to has been answered or is no longer " <>
             "open. Your text is still in the box, and Send now sends it as a new message."
         )}

      {_sent_or_failed, socket} ->
        {:noreply,
         socket
         |> assign(:form, message_form())
         |> assign(:reply_to, nil)
         |> push_event("composer:clear", %{})}
    end
  end

  # The events that add a row to the "Needs you" list, take one off or
  # change one: Joseph's messages and the user's answers, an answer that
  # was lost before Joseph had it, a task's questions and permission
  # requests, and everything that sets or clears a task's `attention`.
  @needs_events ~w(user_notified input_queued input_cancelled input_dropped input_undelivered
                   input_waiting input_unconfirmed input_requeued input_delivered input_wait_over
                   input_requested permission_requested permission_answered permission_expired
                   status_changed session_created stopped_without_report stalled stall_over
                   turn_failed limit_wait blocked peer_wait_over wait_started wait_over
                   chain_paused chain_resumed chain_ended peer_unlinked)

  defp needs_event(socket, %{type: type}) when type in @needs_events do
    before = open_questions(socket)
    socket = socket |> NeedsComponents.load() |> count_waiting()
    now = open_questions(socket)

    # A question that was settled, or opened again, changes its message
    # in the conversation too: the buttons turn grey, or can be pressed
    # again.
    before
    |> MapSet.symmetric_difference(now)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reduce(socket, fn {seq, _decision}, socket -> show_question(socket, seq) end)
  end

  defp needs_event(socket, _event), do: socket

  # The cards above the lists, as the lines that lead to them on a phone.
  defp waiting_cards(permissions, unconfirmed, waiting) do
    held =
      cond do
        unconfirmed ->
          {input, _hold} = unconfirmed
          [%{to: "unconfirmed-#{input.session_id}", title: "Did your message to Joseph arrive?"}]

        waiting && waiting.input ->
          [%{to: "waiting-#{waiting.input.session_id}", title: "Joseph cannot take your message"}]

        true ->
          []
      end

    asked =
      for {event, name, _topics} <- permissions,
          do: %{to: "permission-#{event.session_id}-#{event.seq}", title: name || "Untitled task"}

    Enum.map(held, &Map.put(&1, :why, "Go to the message")) ++
      Enum.map(asked, &Map.put(&1, :why, "Asks for permission. Go to the request"))
  end

  # The questions of the conversation in use that are open in the list.
  # With the reference of each, which is another once the question was
  # answered and is open again.
  defp open_questions(socket) do
    conversation = coordinator_id(socket.assigns.coordinator)

    for %{kind: :question, settled: nil, session_id: ^conversation} = row <-
          socket.assigns.needs ++ socket.assigns.needs_later,
        into: MapSet.new(),
        do: {row.seq, row.decision}
  end

  # Draws the message of a question again, as its row in the list stands.
  defp show_question(socket, seq) do
    conversation = coordinator_id(socket.assigns.coordinator)

    reaction =
      case conversation && Joseph.Needs.get(conversation, seq) do
        %{settled: %{chosen: emoji}} when is_binary(emoji) -> %{emoji: emoji, label: nil}
        _other -> nil
      end

    if conversation, do: show_reaction(socket, conversation, {seq, reaction}), else: socket
  end

  # The yellow number: everything that waits for the user, which is the
  # rows of the "Needs you" list and the open permission requests.
  defp count_waiting(socket) do
    assign(
      socket,
      :attention_count,
      socket.assigns.needs_count + length(socket.assigns.permissions)
    )
  end

  # The events of Joseph's session that can file a message or make, rename
  # or merge a topic.
  @topic_events ~w(user_notified topics_set reacted_to_user input_queued topic_renamed
                   topics_moved)

  # A new session for Joseph replaces the conversation; events of the current one
  # add to it.
  defp coordinator_event(socket, %{type: "session_created", payload: %{"kind" => "coordinator"}}),
    do: new_conversation(socket)

  defp coordinator_event(socket, %{type: "session_created", payload: %{kind: "coordinator"}}),
    do: new_conversation(socket)

  defp coordinator_event(
         %{assigns: %{coordinator: %Session{id: id}}} = socket,
         %{session_id: id} = event
       ) do
    # The messages an event files under topics are drawn again first, so
    # that a question the view now shows comes before its answer.
    socket = refile(socket, id, refiled(event))
    socket = renamed(socket, event)

    # While filtered, a message about something else is counted and not
    # shown.
    socket =
      case {message(event, %{}), Reactions.target(event)} do
        {nil, nil} ->
          socket

        {nil, reaction} ->
          show_reaction(socket, id, reaction)

        {message, _} ->
          add_message(socket, enrich(message, event, Topics.of_messages(id, [event.seq])))
      end

    # The topics' counts and colours, and the colours of the tasks, follow
    # every event that can file a message or make, rename or merge a topic.
    socket =
      if event.type in @topic_events,
        do: socket |> load_topics() |> recolour_tasks(),
        else: socket

    if event.type in ["status_changed", "settings_in_use"],
      do: load_coordinator(socket, :keep),
      else: socket
  end

  defp coordinator_event(socket, _event), do: socket

  # Draws again the cards whose topics or colours have changed, and the
  # filter's bar and the permission requests, which show a task's colour
  # too. A topic's colour is kept in its row, so a card changes only when
  # a topic of its task is made, renamed or merged, or the task is given
  # its first topics.
  defp recolour_tasks(socket) do
    conversation = coordinator_id(socket.assigns.coordinator)
    ids = MapSet.to_list(socket.assigns.page_ids)
    now = Topics.of_tasks(ids, conversation)
    was = socket.assigns.card_topics

    socket =
      for id <- ids,
          Map.get(now, id, []) != Map.get(was, id, []),
          %Session{} = session <- [Sessions.get_session(id)],
          reduce: assign(socket, :card_topics, now) do
        socket -> stream_insert(socket, :tasks, card(session, socket))
      end

    socket =
      case socket.assigns.filter do
        %{id: id} = filter ->
          assign(socket, :filter, %{filter | topics: task_topics(id, socket.assigns.coordinator)})

        nil ->
          socket
      end

    if socket.assigns.permissions != [], do: load_permissions(socket), else: socket
  end

  # A renamed or merged topic changes the filter in view: its name, or its
  # place when it merged into another, and the messages it shows.
  defp renamed(
         %{assigns: %{coordinator: %Session{id: id}, topic: topic}} = socket,
         %{type: "topic_renamed", payload: payload}
       )
       when topic != nil do
    current =
      Topics.get(id, topic.id) ||
        Enum.find(Topics.list(id), &(Topics.key(&1.name) == Topics.key(payload["to"] || "")))

    socket =
      case current do
        nil ->
          assign(socket, :topic, nil)

        %{id: new_id, name: name} = current ->
          assign(socket, :topic, %{id: new_id, name: name, colour: current.colour})
      end

    socket = load_coordinator(socket, :same)

    if current != nil and current.id == topic.id do
      socket
    else
      %{page: page, collapsed: collapsed, search: search} =
        socket.assigns

      filter = if current, do: {:topic, current.id}
      push_patch(socket, to: tasks_path(page, collapsed, search, filter), replace: true)
    end
  end

  # Outside a topic view a rename or a merge changes the names above
  # Joseph's messages, and a merge the colour of the messages it moves.
  defp renamed(socket, %{type: "topic_renamed"}), do: load_coordinator(socket, :same)
  defp renamed(socket, _event), do: socket

  # A reaction changes a message that is already in the conversation, so
  # that message is drawn again where it stands, with the topics the
  # reaction may have filed it under.
  defp show_reaction(socket, session_id, {seq, reaction}) do
    with %{} = event <- Sessions.get_event(session_id, seq),
         %{} = message <- message(event, %{seq => reaction}) do
      redraw(socket, enrich(message, event, Topics.of_messages(session_id, [seq])))
    else
      _ -> socket
    end
  end

  # A new conversation begins with no topics, so a topic filter goes.
  defp new_conversation(socket) do
    had_topic? = socket.assigns.topic != nil

    socket =
      socket
      |> assign(:hidden_count, 0)
      |> assign(:topic, nil)
      |> assign(:unseen, %{})
      |> load_coordinator()
      |> keep_reply()
      |> recolour_tasks()

    if had_topic? do
      %{page: page, collapsed: collapsed, search: search} =
        socket.assigns

      push_patch(socket, to: tasks_path(page, collapsed, search), replace: true)
    else
      socket
    end
  end

  # A reply the reader had begun stays a reply through a new conversation
  # while its message is a question that is still open, which the new
  # conversation can be given whole (`Joseph.Replies`). A reply to any
  # other message becomes a message of its own, because the agent that
  # would read it never saw what it answers.
  defp keep_reply(%{assigns: %{reply_to: %{} = reply}} = socket) do
    case Replies.resolve(
           coordinator_id(socket.assigns.coordinator),
           Map.take(reply, [:session, :message])
         ) do
      {:ok, kept} -> assign(socket, :reply_to, Map.put(kept, :session, reply.session))
      :error -> assign(socket, :reply_to, nil)
    end
  end

  defp keep_reply(socket), do: socket

  # The messages whose topics an event changed: the user's messages a
  # message of Joseph's answers, and those a `topics_set` files.
  defp refiled(%{type: "user_notified", payload: payload}),
    do: for(seq <- field(payload, "answers") || [], is_integer(seq), do: seq)

  defp refiled(%{type: "topics_set", payload: payload}) do
    for %{} = filing <- List.wrap(field(payload, "files")),
        seq = filing["seq"] || filing[:seq],
        is_integer(seq),
        do: seq
  end

  defp refiled(%{type: "topics_moved", payload: payload}) do
    for %{} = move <- List.wrap(field(payload, "moves")),
        seq = move["seq"] || move[:seq],
        is_integer(seq),
        do: seq
  end

  defp refiled(_event), do: []

  # A live event's payload has string keys, as one read from the database.
  defp field(payload, key), do: payload[key]

  defp refile(socket, _session_id, []), do: socket

  defp refile(socket, session_id, seqs) do
    reactions = Joseph.History.reactions_for(session_id, seqs)
    topics = Topics.of_messages(session_id, seqs)

    for seq <- seqs,
        %{} = event <- [Sessions.get_event(session_id, seq)],
        %{} = message <- [message(event, reactions)],
        reduce: socket do
      socket -> redraw(socket, enrich(message, event, topics))
    end
  end

  # Draws a message that is already in the conversation again, as it now
  # stands: in its place if it was shown and still is, taken out if the
  # filter no longer shows it, and put in if it now does. One that comes
  # into a filtered view before the last message shown has its place in
  # the middle, which a stream cannot give it, so the page is read again
  # from where it begins.
  #
  # A message from before the page is not drawn at all: a stream would put
  # it at the end. Only what is counted changes, and the message is drawn
  # as it then stands when the reader goes back to it.
  defp redraw(socket, message) do
    socket = assign(socket, :message_motion, true)
    view = view(socket.assigns)
    shown_ids = socket.assigns.shown_ids
    now? = shown?(message, view, socket.assigns.pinned)
    before? = MapSet.member?(shown_ids, message.id)
    on_page? = on_page?(socket.assigns, message.id)
    socket = update(socket, :unseen, &refiled_unseen(&1, message, now?))

    cond do
      now? and before? and on_page? ->
        stream_insert(socket, :messages, for_view(message, view))

      now? and before? ->
        socket

      now? and Enum.all?(shown_ids, &(&1 < message.id)) ->
        socket
        |> stream_insert(:messages, for_view(message, view))
        |> shown(message.id)

      now? and on_page? ->
        load_coordinator(socket, :same)

      now? ->
        socket |> shown(message.id) |> head_line()

      before? ->
        socket =
          if on_page?, do: stream_delete(socket, :messages, message), else: socket

        socket
        |> update(:shown_ids, &MapSet.delete(&1, message.id))
        |> update(:shown_count_messages, &max(&1 - 1, 0))
        |> head_line()

      true ->
        socket
    end
  end

  # A message the filter now shows is counted. The first one of all is
  # where the page begins.
  defp shown(socket, id) do
    socket
    |> update(:shown_ids, &MapSet.put(&1, id))
    |> update(:shown_count_messages, &(&1 + 1))
    |> update(:loaded_from, &(&1 || id))
  end

  # Whether message `id` is on the page, if the filter shows it: the page
  # holds every shown message from `loaded_from` on.
  defp on_page?(%{loaded_from: from}, id), do: is_integer(from) and id >= from

  # Puts the line that loads earlier messages at the head of the list
  # while the filter shows messages before the page, and takes it away
  # when it shows none. `first?` puts it first again, after messages were
  # added above it: it is taken out and put in afresh, since a stream
  # leaves an item that is on the page where it is whatever place it is
  # inserted at.
  defp head_line(socket, first? \\ false) do
    %{shown_ids: shown_ids, loaded_from: from, earlier?: was?} = socket.assigns
    now? = is_integer(from) and Enum.any?(shown_ids, &(&1 < from))

    cond do
      now? and was? and first? ->
        socket |> stream_delete(:messages, @earlier) |> stream_insert(:messages, @earlier, at: 0)

      now? and not was? ->
        socket |> assign(:earlier?, true) |> stream_insert(:messages, @earlier, at: 0)

      was? and not now? ->
        socket |> assign(:earlier?, false) |> stream_delete(:messages, @earlier)

      true ->
        socket
    end
  end

  # Adds messages above the first on the page: those `take` picks from
  # the numbers of the shown messages before it, which it is given newest
  # first and splits in two. The browser keeps the reader where they are
  # (ScrollBottom), and nothing moves as it does for a new message.
  defp load_earlier(
         %{assigns: %{coordinator: %Session{id: id}, loaded_from: from}} = socket,
         take
       )
       when is_integer(from) do
    {seqs, _left} =
      socket.assigns.shown_ids |> Enum.filter(&(&1 < from)) |> Enum.sort(:desc) |> take.()

    if seqs == [] do
      head_line(socket)
    else
      view = view(socket.assigns)
      reactions = Joseph.History.reactions_for(id, seqs)
      topics = Topics.of_messages(id, seqs)

      # Newest first: each goes in above the one before it.
      messages =
        for event <- Sessions.events_at(id, seqs),
            message = message(event, reactions),
            do: message |> enrich(event, topics) |> for_view(view)

      socket
      |> assign(:message_motion, false)
      |> assign(:loaded_from, Enum.min(seqs))
      |> stream(:messages, messages, at: 0)
      |> head_line(true)
    end
  end

  defp load_earlier(socket, _take), do: socket

  # The messages back to number `seq`, and a few before it.
  defp lead_to(seqs, seq) do
    {back, before} = Enum.split_while(seqs, &(&1 >= seq))
    {lead, left} = Enum.split(before, @lead_in)
    {back ++ lead, left}
  end

  defp earlier_status(%{shown_ids: shown_ids, loaded_from: from}) do
    on_page = Enum.count(shown_ids, &(is_integer(from) and &1 >= from))
    "Showing the latest #{on_page} of #{messages_count(MapSet.size(shown_ids))}."
  end

  # A new message: shown if the filter lets it through, and otherwise
  # counted. A message the user sends in a topic view shows there until
  # Joseph files it. In a topic view a message that is not shown is unseen:
  # it puts a dot on the topic button, and in the list on its topics.
  defp add_message(socket, message) do
    socket = assign(socket, :message_motion, true)
    view = view(socket.assigns)

    socket =
      if sent_here?(message, view),
        do: update(socket, :pinned, &MapSet.put(&1, message.id)),
        else: socket

    if shown?(message, view, socket.assigns.pinned) do
      socket
      |> stream_insert(:messages, for_view(message, view))
      |> shown(message.id)
    else
      socket = update(socket, :hidden_count, &(&1 + 1))

      case view do
        {:topic, _topic} when message.who in [:joseph, :user] ->
          update(socket, :unseen, &Map.put(&1, message.id, topic_ids(message)))

        _ ->
          socket
      end
    end
  end

  # The messages unseen in a topic view, by `seq`, each with the ids of the
  # topics it is filed under, none while it is not filed yet. They are kept
  # for this page alone, and only while a topic is in view.
  defp topic_ids(message), do: Enum.map(message.topics, & &1.id)

  # A message filed again: one now shown is seen, and one still not shown
  # moves to the topics it is filed under now. Only a message already
  # unseen is touched, so sorting older messages lights nothing.
  defp refiled_unseen(unseen, message, shown?) do
    cond do
      not Map.has_key?(unseen, message.id) -> unseen
      shown? -> Map.delete(unseen, message.id)
      true -> Map.put(unseen, message.id, topic_ids(message))
    end
  end

  # Choosing a topic sees its messages; All topics, or a task, sees them all.
  defp seen_in(unseen, %{id: id}),
    do: Map.reject(unseen, fn {_seq, ids} -> id in ids end)

  defp seen_in(_unseen, nil), do: %{}

  # The topics that hold unseen messages, for the dots in the list.
  defp unseen_topics(unseen), do: unseen |> Map.values() |> List.flatten() |> MapSet.new()

  defp load_topics(%{assigns: %{coordinator: %Session{id: id}}} = socket),
    do: assign(socket, :topics, Topics.list(id))

  defp load_topics(socket), do: assign(socket, :topics, [])

  # The events that change what a task's card shows.
  @task_events ~w(session_created status_changed settings_in_use pr_recorded
                  stopped_without_report stalled stall_over turn_failed blocked progress
                  limit_wait limit_resumed wait_declared wait_started wait_over
                  peer_wait_over chain_paused chain_resumed chain_ended peer_unlinked
                  files_removed workspace_kept files_kept workspace_promoted
                  workspace_removed)

  defp task_event(socket, %{type: type} = event) when type in @task_events do
    case Sessions.get_session(event.session_id) do
      %Session{kind: kind} = session when kind != "coordinator" ->
        on_page? = MapSet.member?(socket.assigns.page_ids, session.id)
        first_page? = socket.assigns.page == 1
        searching? = socket.assigns.search != ""
        gone? = not listed?(socket, session)

        cond do
          # A change of status can move a task to another group, and so to
          # another page: read the page again.
          not gone? and type == "status_changed" -> load_tasks(socket)
          # A new task a search does not find changes only the numbers.
          type == "session_created" and gone? -> count_tasks(socket)
          # The list has a task more or a task fewer. The first page, and
          # a page that has lost one of its own, is read again. Any other
          # page is left as the reader has it, with the numbers put right.
          type == "session_created" and first_page? -> load_tasks(socket)
          type == "session_created" -> socket |> update(:new_count, &(&1 + 1)) |> count_tasks()
          gone? and (on_page? or (first_page? and not searching?)) -> load_tasks(socket)
          gone? -> count_tasks(socket)
          # The task stays where it is on the page, with its news.
          on_page? -> socket |> stream_insert(:tasks, card(session, socket)) |> count_tasks()
          # A task a search has come to find takes its place on the first
          # page of what it found.
          searching? and first_page? -> load_tasks(socket)
          true -> count_tasks(socket)
        end

      _ ->
        socket
    end
  end

  defp task_event(socket, _event), do: socket

  # A task that is archived while the conversation is filtered by it stops
  # being the filter.
  defp filter_event(
         %{assigns: %{filter: %{id: id}}} = socket,
         %{session_id: id, type: "status_changed"}
       ) do
    case Sessions.get_session(id) do
      %Session{status: "archived"} ->
        %{page: page, collapsed: collapsed, search: search} =
          socket.assigns

        push_patch(socket, to: tasks_path(page, collapsed, search))

      _ ->
        socket
    end
  end

  defp filter_event(socket, _event), do: socket

  # Whether the list, as it is filtered, holds the task: its group is open
  # and the search finds it.
  defp listed?(%{assigns: %{search: ""}} = socket, session),
    do: not MapSet.member?(socket.assigns.collapsed, Sessions.group(session))

  defp listed?(socket, session),
    do: Tasks.count_tasks([id: session.id] ++ list_filter(socket)) > 0

  @per_page 20

  # Reads the page of tasks the address asks for. A page past the end
  # shows the last one there is. `motion` says whether the browser
  # animates what came and went (the `TaskMotion` hook): yes for a live
  # change, which is the default.
  defp load_tasks(socket, motion \\ true) do
    socket = assign(socket, :task_motion, motion)
    filter = list_filter(socket)
    listed = Tasks.count_tasks(filter)
    page_count = max(ceil(listed / @per_page), 1)
    page = min(socket.assigns.page, page_count)

    tasks =
      Tasks.list_tasks(
        filter ++ [order: :grouped, limit: @per_page, offset: (page - 1) * @per_page]
      )

    # The cards' addresses carry the page, so it is set before they are made,
    # and the headings need the size of each group.
    socket = socket |> assign(:page, page) |> assign(:group_counts, group_counts(socket))

    cards = tasks(tasks, socket)

    socket
    |> assign(:page_ids, MapSet.new(tasks, & &1.id))
    |> assign(:page_groups, Map.new(tasks, &{&1.id, Sessions.group(&1)}))
    |> assign(:card_topics, Map.new(cards, &{&1.session.id, &1.topics}))
    |> assign(:shown_count, length(tasks))
    |> assign(:new_count, 0)
    |> stream(:tasks, with_headings(cards, socket), reset: true)
    |> count_tasks(listed)
  end

  defp count_tasks(socket) do
    count_tasks(socket, Tasks.count_tasks(list_filter(socket)))
  end

  # The order the list is read in: the newest first, or grouped by status.
  # The group titles for running and waiting tasks take the status chips' colours.
  defp group_tone(:active), do: "text-[color:var(--glass-info)]"
  defp group_tone(:paused), do: "text-[color:var(--glass-warning)]"
  defp group_tone(_group), do: nil

  defp group_title(:active), do: "Active"
  defp group_title(:paused), do: "Paused"
  defp group_title(:queued), do: "Queued"
  defp group_title(:finished), do: "Finished"
  defp group_title(:archived), do: "Archived"

  defp task_dom_id(%{heading: group}), do: "tasks-group-#{group}"
  defp task_dom_id(%{session: session}), do: "task-" <> session.id

  # A heading goes in front of the first task of each open group on the
  # page, and a closed group has its heading alone. Headings are items of
  # the stream too, so a change of page replaces them with the cards.
  #
  # A closed group's tasks are not in the list, so it takes the place the
  # tasks before it end at: the page that holds the last of them, or the
  # first page when none come before it.
  defp with_headings(items, socket) do
    %{collapsed: collapsed, group_counts: counts, page: page} = socket.assigns

    shown =
      items
      |> Enum.chunk_by(&Sessions.group(&1.session))
      |> Enum.flat_map(fn [first | _] = chunk ->
        group = Sessions.group(first.session)
        [{group, heading(group, counts, collapsed)} | Enum.map(chunk, &{group, &1})]
      end)

    closed =
      for group <- Sessions.groups(),
          MapSet.member?(collapsed, group),
          Map.get(counts, group, 0) > 0,
          closed_page(group, counts, collapsed) == page,
          do: group

    Enum.reduce(closed, shown, fn group, acc ->
      rank = Enum.find_index(Sessions.groups(), &(&1 == group))
      {before, rest} = Enum.split_while(acc, fn {g, _} -> group_rank(g) < rank end)
      before ++ [{group, heading(group, counts, collapsed)}] ++ rest
    end)
    |> Enum.map(&elem(&1, 1))
  end

  defp group_rank(group), do: Enum.find_index(Sessions.groups(), &(&1 == group))

  defp heading(group, counts, collapsed) do
    %{
      heading: group,
      count: Map.get(counts, group, 0),
      collapsed?: MapSet.member?(collapsed, group)
    }
  end

  # The page a closed group's heading is on: the one the tasks listed before
  # it end on.
  defp closed_page(group, counts, collapsed) do
    before =
      for g <- Sessions.groups(),
          group_rank(g) < group_rank(group),
          not MapSet.member?(collapsed, g),
          reduce: 0,
          do: (n -> n + Map.get(counts, g, 0))

    max(ceil(before / @per_page), 1)
  end

  # What the list holds: the tasks of the open groups, archived ones
  # included, and the tasks a search finds.
  defp list_filter(socket) do
    [
      include_archived: true,
      groups: Sessions.groups() -- MapSet.to_list(socket.assigns.collapsed),
      search: socket.assigns.search
    ]
  end

  # The numbers beside the list: how many tasks it has over all its pages,
  # how many tasks there are that are not archived, and how many of those
  # wait for someone, for input or because they stopped without a report
  # or went quiet. The last is the marker on the button that opens the
  # tasks panel. The ones that wait and are not on this page are counted in
  # the notice above the list, and while searching only those the search
  # finds.
  defp count_tasks(socket, listed) do
    summary = Tasks.summary()
    counts = group_counts(socket)

    socket
    |> assign(:listed_count, listed)
    |> assign(:group_counts, counts)
    |> assign(:matching_count, counts |> Map.values() |> Enum.sum())
    |> assign(:page_count, max(ceil(listed / @per_page), 1))
    |> assign(:task_count, Tasks.count_tasks())
    |> assign(:task_summary, summary)
    |> assign(:pager_tones, pager_tones(socket))
  end

  defp group_counts(socket) do
    Tasks.group_counts(include_archived: true, search: socket.assigns.search)
  end

  # What lies in each direction from this page, for the colour of the
  # Previous and Next buttons: `:paused` when a task that waits for the user
  # or is queued or starting is on any page that way, otherwise `:running`
  # when a running one is, otherwise nil. This is the rule of the dot on the
  # phone's tasks button (`Joseph.Tasks.summary/0`), so that the two agree.
  # Only tasks not yet finished are looked at, and the page each is on is
  # worked out as the order puts it: the tasks listed before it, counted.
  @doc false
  def pager_tones(socket) do
    first = (socket.assigns.page - 1) * @per_page
    last = socket.assigns.page * @per_page

    tones =
      [
        unfinished: true,
        groups: Keyword.fetch!(list_filter(socket), :groups),
        search: socket.assigns.search
      ]
      |> Tasks.list_tasks()
      |> Enum.reject(&MapSet.member?(socket.assigns.page_ids, &1.id))
      |> Enum.flat_map(fn session ->
        tone = tone_of(session)

        position =
          Tasks.count_tasks([newer_than: session, order: :grouped] ++ list_filter(socket))

        cond do
          is_nil(tone) -> []
          position < first -> [{:before, tone}]
          position >= last -> [{:after, tone}]
          true -> []
        end
      end)

    %{before: strongest(tones, :before), after: strongest(tones, :after)}
  end

  # The same rule as the dot on the phone's tasks button
  # (`Joseph.Tasks.summary/0`): a task that needs the user (waiting for
  # input, or with an `attention`) or is queued or starting is `:paused`,
  # yellow; one in a turn is `:running`, blue; any other is nil.
  defp tone_of(%{attention: attention}) when not is_nil(attention), do: :paused
  defp tone_of(%{status: status}) when status in ~w(waiting_input queued starting), do: :paused
  defp tone_of(%{status: "running"}), do: :running
  defp tone_of(_session), do: nil

  defp strongest(tones, side) do
    found = for {^side, tone} <- tones, do: tone

    cond do
      :paused in found -> :paused
      :running in found -> :running
      true -> nil
    end
  end

  # The words that go with the colour, so it is not the only cue.
  defp pager_label(base, tone) do
    case tone do
      :paused -> base <> ", tasks waiting for you"
      :running -> base <> ", tasks running"
      nil -> base
    end
  end

  # The address of the dashboard with the list and the conversation as
  # given: the page of tasks, the groups that are closed, the search and the
  # task the conversation is filtered by. Every link that changes one of
  # them passes the others on, so none is lost.
  # `filter` is what the conversation is filtered by: a task's ID, or
  # `{:topic, id}`. The two are one or the other.
  #
  # Every group is open but Archived. The address names only the groups that
  # are not as they are by default: `collapsed=active+paused` for the ones
  # closed, `expanded=archived` for the one opened.
  defp tasks_path(page, collapsed, search, filter \\ nil) do
    query =
      if(page > 1, do: [page: page], else: []) ++
        group_query(:collapsed, MapSet.difference(collapsed, @collapsed_by_default)) ++
        group_query(:expanded, MapSet.difference(@collapsed_by_default, collapsed)) ++
        if(search != "", do: [search: search], else: []) ++
        case filter do
          nil -> []
          {:topic, id} -> [topic: id]
          task_id -> [task: task_id]
        end

    ~p"/?#{query}"
  end

  defp group_query(key, groups) do
    case Enum.filter(Sessions.groups(), &MapSet.member?(groups, &1)) do
      [] -> []
      listed -> [{key, Enum.map_join(listed, " ", &Atom.to_string/1)}]
    end
  end

  # The groups that are closed, from the address: the defaults, with the
  # ones `collapsed` names added and the ones `expanded` names taken out.
  defp collapsed_groups(params) do
    @collapsed_by_default
    |> MapSet.union(group_list(params["collapsed"]))
    |> MapSet.difference(group_list(params["expanded"]))
  end

  defp group_list(value) when is_binary(value) do
    value
    |> String.split([" ", ","], trim: true)
    |> Enum.flat_map(fn name ->
      case Map.fetch(@group_names, name) do
        {:ok, group} -> [group]
        :error -> []
      end
    end)
    |> MapSet.new()
  end

  defp group_list(_value), do: MapSet.new()

  defp conv_filter(%{topic: %{id: id}}), do: {:topic, id}
  defp conv_filter(%{filter: filter}), do: filter_id(filter)

  defp search_status("", _listed), do: ""
  defp search_status(search, 0), do: "No tasks match “#{search}”."
  defp search_status(search, 1), do: "1 task matches “#{search}”."
  defp search_status(search, listed), do: "#{listed} tasks match “#{search}”."

  # Which tasks of how many the page shows, such as `21 to 40 of 57`.
  defp range_label(_page, 0, listed), do: "None of #{listed}"

  defp range_label(page, shown, listed) do
    first = (page - 1) * @per_page + 1
    "#{first} to #{first + shown - 1} of #{listed}"
  end

  defp new_tasks_label(1), do: "1 new task"
  defp new_tasks_label(count), do: "#{count} new tasks"

  # The button's name says what its dot and count show: how many tasks
  # need the user, are queued or starting, or are running, or that all are
  # done.
  defp tasks_button_label(%{state: :none}, 0), do: "Tasks"
  defp tasks_button_label(%{state: :done}, 0), do: "Tasks, all done"

  defp tasks_button_label(summary, waiting) do
    parts =
      for {count, words} <- [
            {waiting, "needs you"},
            {summary.queued, "waiting to start"},
            {summary.running, "running"}
          ],
          count > 0,
          do: "#{count} #{words}"

    Enum.join(["Tasks" | parts], ", ")
  end

  # The tasks panel opens and closes in the browser, so it answers at once
  # and stays as it is while the server sends changes to the list.
  defp open_tasks do
    %JS{}
    |> JS.set_attribute({"data-open", "true"}, to: "#tasks-panel")
    |> JS.set_attribute({"data-open", "true"}, to: "#tasks-backdrop")
    |> JS.set_attribute({"aria-expanded", "true"}, to: "#tasks-open")
    |> JS.push_focus(to: "#tasks-open")
    |> JS.focus(to: "#tasks-close")
  end

  defp close_tasks do
    %JS{}
    |> JS.remove_attribute("data-open", to: "#tasks-panel")
    |> JS.remove_attribute("data-open", to: "#tasks-backdrop")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#tasks-open")
    |> JS.pop_focus()
  end

  # Reads Joseph's session and, unless `messages` is `:keep`, the
  # conversation afresh, which the browser does not animate (`data-motion`
  # on `#messages`, which `add_message/2` and `redraw/2` turn on for a
  # live change). `:latest` draws the latest page of it, and `:same` every
  # message from the first that is on the page now, so that a reader who
  # went back stays where they are.
  defp load_coordinator(socket, messages \\ :latest)

  defp load_coordinator(socket, :keep), do: assign(socket, :coordinator, Sessions.coordinator())

  defp load_coordinator(socket, messages) when messages in [:latest, :same] do
    coordinator = Sessions.coordinator()
    socket = socket |> assign(:coordinator, coordinator) |> assign(:message_motion, false)

    case coordinator do
      nil ->
        socket
        |> assign(:shown_count_messages, 0)
        |> assign(:shown_ids, MapSet.new())
        |> assign(:loaded_from, nil)
        |> assign(:earlier?, false)
        |> assign(:pinned, MapSet.new())
        |> assign(:topics, [])
        |> stream(:messages, [], reset: true)

      %Session{} ->
        events = Sessions.list_events(coordinator.id)
        reactions = Reactions.of(events)
        filed = Topics.of_conversation(coordinator.id)
        view = view(socket.assigns)

        all =
          for event <- events,
              message = message(event, reactions),
              do: enrich(message, event, filed)

        pinned = for message <- all, sent_here?(message, view), into: MapSet.new(), do: message.id
        shown = for message <- all, shown?(message, view, pinned), do: message
        page = page(shown, messages == :same && socket.assigns.loaded_from)
        earlier? = length(page) < length(shown)
        items = for message <- page, do: for_view(message, view)

        socket
        |> assign(:shown_count_messages, length(shown))
        |> assign(:shown_ids, MapSet.new(shown, & &1.id))
        |> assign(:loaded_from, first_id(page))
        |> assign(:earlier?, earlier?)
        |> assign(:pinned, pinned)
        |> load_topics()
        |> stream(:messages, if(earlier?, do: [@earlier | items], else: items), reset: true)
    end
  end

  defp first_id([%{id: id} | _]), do: id
  defp first_id([]), do: nil

  # The messages to draw of those the filter shows: the latest page, or
  # every message from number `from` on when that is more.
  defp page(shown, from) do
    latest = Enum.take(shown, -@page_size)
    kept = if is_integer(from), do: Enum.drop_while(shown, &(&1.id < from)), else: []
    if length(kept) > length(latest), do: kept, else: latest
  end

  defp not_started(:unanswered),
    do:
      "Joseph's session is slow to answer, so it is not known whether the conversation started. " <>
        "Wait a moment and reload the page before you try again."

  defp not_started(reason), do: "Not started: #{inspect(reason)}"

  defp load_permissions(socket) do
    events = Sessions.open_permissions()
    known = socket.assigns[:permission_views] || %{}

    permissions =
      for event <- events do
        session = Sessions.get_session(event.session_id)
        {event, session_title(session), task_topics(session.id, socket.assigns.coordinator)}
      end

    socket
    |> assign(:permissions, permissions)
    |> assign(:permission_views, JosephWeb.PermissionComponents.views(events, known))
    |> count_waiting()
    |> load_held()
  end

  # Joseph's own message that may or may not have arrived. No other agent
  # is told of it, so the conversation asks the user itself.
  defp load_held(socket) do
    case load_coordinator(socket, :keep) do
      %{assigns: %{coordinator: %Session{id: id} = joseph}} = socket ->
        assign(socket,
          unconfirmed: Sessions.unconfirmed_input(id),
          waiting: Sessions.waiting_message(joseph)
        )

      socket ->
        assign(socket, unconfirmed: nil, waiting: nil)
    end
  end

  # Whether a message is shown in `view`: every message when there is no
  # filter. Under a task, Joseph's messages about the task. Under a topic,
  # the messages filed under it, and the user's messages sent while it was
  # in view (`pinned`) as long as nothing has filed them, so that the user
  # sees what they typed. The view itself files nothing: once Joseph files
  # such a message elsewhere it leaves the view. A marker is about the whole conversation and is always
  # shown, so a compaction started from a filtered view is seen to end.
  defp shown?(_message, nil, _pinned), do: true
  defp shown?(%{who: :marker}, _view, _pinned), do: true
  defp shown?(%{who: :joseph, tasks: tasks}, {:task, %{id: id}}, _pinned), do: id in tasks
  defp shown?(_message, {:task, _task}, _pinned), do: false

  defp shown?(message, {:topic, %{id: id}}, pinned) do
    Enum.any?(message.topics, &(&1.id == id)) or
      (message.topics == [] and MapSet.member?(pinned, message.id))
  end

  # A message with the topics it is filed under and the topic it was sent
  # in (the user's).
  defp enrich(message, event, filed) do
    Map.merge(message, %{
      topics:
        for(topic <- Map.get(filed, message.id, []), do: Map.take(topic, [:id, :name, :colour])),
      sent_in: if(message.who == :user, do: event.payload["topic"])
    })
  end

  defp sent_here?(%{who: :user, sent_in: name}, {:topic, topic}) when is_binary(name),
    do: Topics.key(name) == Topics.key(topic.name)

  defp sent_here?(_message, _view), do: false

  # What the message shows of its topics in `view`: under a topic, the
  # names of the topics of a message shown there that is filed elsewhere.
  # Otherwise the topics above a message of Joseph's (`labels`), which say
  # what its colour is, unless General is all it has.
  defp for_view(%{who: who} = message, {:topic, topic}) when who != :marker do
    elsewhere =
      if Enum.any?(message.topics, &(&1.id == topic.id)),
        do: [],
        else: Enum.map(message.topics, & &1.name)

    Map.merge(message, %{elsewhere: elsewhere, labels: []})
  end

  defp for_view(%{topics: topics} = message, _view) do
    labels = if Topics.colour(topics), do: topics, else: []
    Map.merge(message, %{elsewhere: [], labels: labels})
  end

  defp for_view(message, _view), do: Map.merge(message, %{elsewhere: [], labels: []})

  defp messages_label(nil), do: nil
  defp messages_label({:topic, topic}), do: "Messages in the topic #{topic.name}"
  defp messages_label({:task, task}), do: "Messages about #{task.name}"

  # What the cards of `sessions` show. The latest progress notes are read
  # in one query for all of them.
  defp tasks(sessions, socket) do
    ids = Enum.map(sessions, & &1.id)
    notes = Sessions.latest_progress(ids)
    waits = Sessions.waits(sessions)
    began = ids |> Enum.filter(&running?(sessions, &1)) |> Sessions.turns_began()
    topics = Topics.of_tasks(ids, coordinator_id(socket.assigns.coordinator))
    icons = Icons.versions()

    Enum.map(
      sessions,
      fn %{id: id} = session ->
        session
        |> task(notes[id], began[id], Map.get(topics, id, []), icons, socket)
        |> Map.put(:wait, waits[id])
      end
    )
  end

  defp running?(sessions, id), do: Enum.any?(sessions, &(&1.id == id and &1.status == "running"))

  # The card of one task, as it is now.
  defp card(%Session{} = session, socket), do: hd(tasks([session], socket))

  # A task's card, with whether the conversation is filtered by it and the
  # address its card leads to: the filter by the task, or none when it is
  # the filter already. The address keeps the page, the archived tasks and
  # the search as they are.
  defp task(%Session{} = session, note, turn_began, topics, icons, socket) do
    workspace = Workspaces.get(session.workspace_id)

    %{page: page, collapsed: collapsed, search: search, filter: filter} =
      socket.assigns

    active? = filter_id(filter) == session.id

    %{
      session: session,
      workspace: workspace_label(workspace),
      icon: Icons.url_for(workspace, icons),
      topics: topics,
      colour: Topics.colour(topics),
      note: if(progress_note?(session, note), do: note),
      quiet_since: quiet_since(session, note, turn_began),
      active?: active?,
      files: files(session, workspace),
      filter_path: tasks_path(page, collapsed, search, if(active?, do: nil, else: session.id))
    }
  end

  # What has become of an archived task's files: kept until a time, on
  # their way, or gone. Nothing is said of a named workspace or the direct
  # lane's checkout, which an archive never removes, nor of a task that is
  # not archived.
  defp files(%Session{status: "archived"}, %Workspace{type: "named"}), do: nil
  defp files(%Session{status: "archived"}, %Workspace{lane: "direct"}), do: nil

  defp files(%Session{status: "archived"} = session, workspace) do
    cond do
      session.files_removed_at != nil ->
        :removed

      # Gone before the task was archived, as a scratch area goes once its
      # own time is over: there is nothing an unarchive could bring back.
      match?(
        %Workspace{type: type, removed_at: %DateTime{}} when type in ~w(scratch repo),
        workspace
      ) ->
        :removed

      due = Joseph.Sessions.Cleanup.removal_due(session) ->
        cond do
          DateTime.compare(due, DateTime.utc_now()) != :gt -> :removing
          Joseph.Sessions.Cleanup.early?() -> {:kept_unless_low, due}
          true -> {:kept, due}
        end

      # The grace period is over and something is still there: another
      # task uses the workspace, or the clean-up could not remove it yet
      # (a worktree with work that is not committed), and tries again.
      workspace && Workspaces.in_use?(workspace) ->
        :shared

      true ->
        :left
    end
  end

  defp files(_session, _workspace), do: nil

  defp message_form, do: to_form(%{"body" => ""}, as: :message)

  # The drafts are few, and the view needs to count them and to know when
  # there are none, so they are an ordinary list and not a stream. `notice`
  # is what this page just did, read out with the count. A change made on
  # another page keeps the notice out, and the count is then read alone.
  defp load_drafts(socket, notice \\ nil) do
    drafts = Drafts.list()
    ids = MapSet.new(drafts, & &1.id)

    to_delete =
      if socket.assigns[:draft_to_delete] in ids, do: socket.assigns.draft_to_delete

    socket
    |> assign(:drafts, drafts)
    |> assign(:drafts_open?, drafts != [] and socket.assigns[:drafts_open?] == true)
    |> assign(:draft_to_delete, to_delete)
    |> assign(:drafts_status, drafts_status(notice, length(drafts)))
  end

  defp drafts_status(nil, 0), do: ""
  defp drafts_status(nil, count), do: drafts_count(count)
  defp drafts_status(notice, count), do: "#{notice} #{drafts_count(count)}"

  defp drafts_count(0), do: "No drafts stashed."
  defp drafts_count(1), do: "1 draft stashed."
  defp drafts_count(count), do: "#{count} drafts stashed."

  # The start of a draft, enough to tell it from the others. The list
  # shows two lines of it.
  defp preview(body), do: body |> String.trim() |> String.slice(0, 240)

  # The two stash buttons share a place, a size and a look, so that one
  # taking over from the other moves nothing.
  defp draft_button_class do
    [
      "relative grid size-8 cursor-pointer place-items-center rounded-full text-ink-muted transition",
      "pointer-coarse:size-11",
      "hover:bg-fill hover:text-ink active:scale-[0.95]",
      "focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-primary",
      "aria-expanded:bg-fill aria-expanded:text-ink"
    ]
  end

  defp draft_count_class do
    [
      "absolute -right-0.5 -top-0.5 grid h-4 min-w-4 place-items-center rounded-full bg-primary px-1",
      "pointer-coarse:right-1 pointer-coarse:top-1",
      "text-[10px] font-semibold tabular-nums text-primary-content"
    ]
  end

  # A button in the conversation's header: a square with an icon on a narrow
  # screen, and the icon with its words from `sm` up.
  defp header_button_class do
    [
      "glass-btn glass-btn-quiet shrink-0 gap-1.5 px-3 text-xs",
      "max-sm:w-10 max-sm:px-0 pointer-coarse:max-sm:w-11"
    ]
  end
end
