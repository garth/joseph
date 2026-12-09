defmodule JosephWeb.DashboardLive do
  @moduledoc """
  The front page: the conversation with the coordinator (shown to the user
  as Joseph), what is waiting for the user's decision, and every task.
  """

  use JosephWeb, :live_view

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks
  alias Joseph.Workspaces

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Sessions.subscribe_all()

    tasks = Enum.reverse(Tasks.list_tasks())

    socket =
      socket
      |> assign(:page_title, "Dashboard")
      |> assign(:form, message_form())
      |> count_tasks(tasks)
      |> assign(:show_archived?, false)
      |> stream_configure(:tasks, dom_id: &("task-" <> &1.session.id))
      |> stream(:tasks, Enum.map(tasks, &task/1))
      |> stream(:messages, [])
      |> load_coordinator()
      |> load_permissions()

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} fill>
      <:actions>
        <%!-- Only below the lg width, where the tasks are in a panel. --%>
        <button
          type="button"
          id="tasks-open"
          phx-click={open_tasks()}
          aria-label={tasks_button_label(@attention_count)}
          aria-controls="tasks-panel"
          aria-expanded="false"
          title="Tasks"
          class="relative grid size-9 cursor-pointer place-items-center rounded-md text-base-content/70 transition hover:bg-base-200 hover:text-base-content focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary lg:hidden"
        >
          <.icon name="hero-queue-list" class="size-5" />
          <span
            :if={@attention_count > 0}
            id="tasks-attention"
            class="absolute -right-0.5 -top-0.5 grid h-4 min-w-4 place-items-center rounded-full bg-warning px-1 text-[10px] font-semibold tabular-nums text-warning-content"
          >
            {@attention_count}
          </span>
        </button>
      </:actions>
      <%!-- The page is as tall as the screen and does not scroll: the messages
      scroll inside the conversation, and the tasks inside their own box. --%>
      <div class="flex min-h-0 flex-1 flex-col gap-4 lg:grid lg:grid-cols-[minmax(0,1fr)_24rem] lg:grid-rows-[minmax(0,1fr)]">
        <section
          id="conversation"
          class="flex min-h-0 flex-1 flex-col overflow-hidden rounded-xl bg-base-100 ring-1 ring-base-300"
        >
          <%!-- On a narrow screen the two buttons are icons only, so that they
          stay on one line. Their names are in aria-label and title. --%>
          <header class="flex h-12 items-center gap-1 border-b border-base-300 pl-4 pr-2">
            <h1 class="sr-only">Conversation with Joseph</h1>
            <.status :if={@coordinator} status={@coordinator.status} />
            <span
              :if={@coordinator && @coordinator.harness}
              id="coordinator-settings"
              class="hidden truncate text-xs text-base-content/60 sm:inline"
            >
              {settings_label(@coordinator)}
            </span>
            <button
              :if={@coordinator}
              type="button"
              id="new-conversation"
              phx-click="new_conversation"
              data-confirm="Reset the conversation? Joseph will not remember this one. Tasks carry on."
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

          <div
            id="messages"
            phx-update="stream"
            phx-hook="ScrollBottom"
            class="min-h-0 flex-1 space-y-3 overflow-y-auto overscroll-contain px-4 py-4"
          >
            <div
              id="messages-empty"
              class="hidden only:flex h-full flex-col items-center justify-center gap-2 text-center text-sm text-base-content/60"
            >
              <.icon name="hero-chat-bubble-left-right" class="size-8 opacity-50" />
              <p>Tell Joseph what you want done. It hands the work to a task and reports back.</p>
            </div>
            <div
              :for={{id, message} <- @streams.messages}
              id={id}
              class={["flex", message.who == :user && "justify-end"]}
            >
              <%!-- A message from Joseph has its left edge in the colour of
              the project it is about, and the project's name above it. --%>
              <div
                data-projects={message.who == :joseph && Enum.join(message.projects, " ")}
                style={project_bar_style(message.projects)}
                class={[
                  "max-w-[85%] rounded-2xl py-2 pr-3.5 text-sm leading-relaxed shadow-xs",
                  message.who == :user && "rounded-br-sm bg-primary pl-3.5 text-primary-content",
                  message.who == :joseph && "project-bar rounded-bl-sm bg-base-200 pl-4.5"
                ]}
              >
                <p
                  :if={message.projects != []}
                  id={"#{id}-projects"}
                  class="mb-1 flex flex-wrap items-center gap-x-2.5 text-[11px] font-medium leading-4 text-base-content/70"
                >
                  <.project :for={name <- message.projects} name={name} />
                </p>
                <%!-- The text stays on one line with its tags: the paragraph keeps
                white space, so a line break here would show as padding. --%>
                <p
                  :if={message.who == :user}
                  class="whitespace-pre-wrap break-words"
                  phx-no-format
                >{message.text}</p>
                <div :if={message.who == :joseph} class="markdown break-words">
                  {JosephWeb.Markdown.to_html(message.text)}
                </div>
                <.clock id={"#{id}-at"} at={message.at} class="mt-1 block text-[10px] opacity-60" />
              </div>
            </div>
          </div>

          <div
            :if={@coordinator && @coordinator.status in ~w(starting running)}
            id="coordinator-busy"
            class="flex items-center gap-2 px-4 pb-2 text-xs text-base-content/60"
          >
            <span class="size-1.5 rounded-full bg-info motion-safe:animate-pulse" />
            {if @coordinator.status == "starting", do: "Starting", else: "Working"}
          </div>

          <div :if={!@coordinator} id="coordinator-missing" class="border-t border-base-300 p-4">
            <p class="mb-2 text-sm text-base-content/70">Joseph is not running.</p>
            <.action id="start-coordinator" variant="primary" phx-click="start_coordinator">
              Start Joseph
            </.action>
          </div>

          <.form
            :if={@coordinator}
            for={@form}
            id="message-form"
            phx-submit="send"
            class="flex items-end gap-2 border-t border-base-300 p-3"
          >
            <%!-- The box is the browser's to keep: it holds a draft and its own
            height, which a change from the server must not undo. --%>
            <div id="message-composer" phx-update="ignore" class="flex min-w-0 flex-1">
              <textarea
                id="message-body"
                name={@form[:body].name}
                rows="1"
                phx-hook="Composer"
                data-max-lines="6"
                aria-label="Message to Joseph"
                placeholder="Message Joseph"
                class="min-h-10 min-w-0 flex-1 resize-none overscroll-contain rounded-lg bg-base-200 px-3 py-2 text-sm outline-none ring-1 ring-transparent transition-colors focus:bg-base-100 focus:ring-primary"
              ></textarea>
            </div>
            <.action id="message-send" variant="primary" type="submit" class="h-10">
              <.icon name="hero-paper-airplane" class="size-4" />
              <span class="sr-only sm:not-sr-only">Send</span>
            </.action>
          </.form>
        </section>

        <%!-- Below the lg width the aside is not a box of its own: a request
        for a decision goes above the conversation, and the tasks are in a
        panel that slides in from the right. --%>
        <aside class="contents lg:flex lg:min-h-0 lg:flex-col lg:gap-4 lg:overflow-y-auto">
          <%!-- On a narrow screen the requests take no more than two fifths of
          its height and scroll past that, so the conversation keeps its
          room. The padding leaves space for the cards' outlines. --%>
          <section
            :if={@permissions != []}
            id="permissions"
            class="space-y-2 max-lg:order-first max-lg:-m-1 max-lg:max-h-[40dvh] max-lg:shrink-0 max-lg:overflow-y-auto max-lg:overscroll-contain max-lg:p-1"
          >
            <h2 class="px-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
              Needs your decision
            </h2>
            <.permission
              :for={{event, name, project} <- @permissions}
              event={event}
              session_name={name}
              project={project}
            />
          </section>

          <div
            id="tasks-backdrop"
            aria-hidden="true"
            phx-click={close_tasks()}
            class={[
              "invisible fixed inset-0 z-30 bg-black/50 opacity-0 lg:hidden",
              "transition-[opacity,visibility] duration-200 motion-reduce:transition-none",
              "data-[open]:visible data-[open]:opacity-100"
            ]}
          >
          </div>

          <%!-- Only the slide is animated on the way in, so the panel can take
          the focus at once. On the way out it stays visible until the slide
          has finished. --%>
          <section
            id="tasks-panel"
            aria-label="Tasks"
            phx-window-keydown={close_tasks()}
            phx-key="escape"
            class={[
              "space-y-2",
              "max-lg:invisible max-lg:fixed max-lg:inset-y-0 max-lg:right-0 max-lg:z-40",
              "max-lg:w-[min(22rem,88vw)] max-lg:translate-x-full max-lg:overflow-y-auto",
              "max-lg:overscroll-contain max-lg:border-l max-lg:border-base-300",
              "max-lg:bg-base-200 max-lg:p-4 max-lg:shadow-2xl",
              "max-lg:transition-[translate,visibility] max-lg:duration-200",
              "motion-reduce:transition-none",
              "max-lg:data-[open]:visible max-lg:data-[open]:translate-x-0",
              "max-lg:data-[open]:transition-[translate]"
            ]}
          >
            <div class="flex items-center gap-1">
              <h2 class="flex flex-1 items-center justify-between px-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                Tasks <span id="task-count" class="tabular-nums">{@task_count}</span>
              </h2>
              <button
                type="button"
                id="tasks-close"
                phx-click={close_tasks()}
                aria-label="Close the tasks"
                title="Close"
                class="grid size-9 cursor-pointer place-items-center rounded-md text-base-content/70 transition hover:bg-base-300 hover:text-base-content focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary lg:hidden"
              >
                <.icon name="hero-x-mark" class="size-5" />
              </button>
            </div>
            <button
              type="button"
              id="toggle-archived"
              phx-click="toggle_archived"
              class="cursor-pointer px-1 text-xs text-base-content/60 transition hover:text-base-content"
            >
              {if @show_archived?, do: "Hide archived tasks", else: "Show archived tasks"}
            </button>
            <div id="tasks" phx-update="stream" class="space-y-2">
              <div
                id="tasks-empty"
                class="hidden only:block rounded-xl border border-dashed border-base-300 p-6 text-center text-sm text-base-content/60"
              >
                No tasks yet.
              </div>
              <%!-- The pull request is a link of its own, so it sits beside
                    the link to the session and not inside it. --%>
              <div
                :for={{id, task} <- @streams.tasks}
                id={id}
                data-project={task.project}
                title={project_title(task.project)}
                style={project_bar_style(task.project)}
                class="project-bar group rounded-xl bg-base-100 ring-1 ring-base-300 transition hover:-translate-y-px hover:shadow-md hover:ring-primary/40"
              >
                <.link
                  id={"#{id}-link"}
                  navigate={~p"/sessions/#{task.session.id}"}
                  class="block rounded-xl py-3 pl-4 pr-3"
                >
                  <%!-- The terminal icon marks the card as the way to the task's
                  terminal, as on the link to Joseph's own. --%>
                  <div class="flex items-center gap-2">
                    <.icon
                      name="hero-command-line-mini"
                      class="size-4 shrink-0 text-base-content/50 transition group-hover:text-primary"
                    />
                    <p class="min-w-0 flex-1 truncate text-sm font-medium">
                      {task.session.name || "Untitled task"}
                    </p>
                    <.status status={task.session.status} attention={task.session.attention} />
                  </div>
                  <p class="mt-1 flex items-center gap-1.5 truncate text-xs text-base-content/60">
                    <%!-- The folder is in the project's colour, which the
                    name beside it explains. --%>
                    <span
                      class="inline-flex shrink-0"
                      style={task.project && "color: #{project_colour(task.project)}"}
                    >
                      <.icon name="hero-folder-mini" class="size-3.5" />
                    </span>
                    <span class="truncate">{task.workspace || "no workspace"}</span>
                    <.clock id={"#{id}-at"} at={task.session.created_at} class="ml-auto shrink-0" />
                  </p>
                  <p
                    :if={task.session.harness}
                    id={"#{id}-settings"}
                    class="mt-1 flex items-center gap-1.5 truncate text-xs text-base-content/60"
                  >
                    <.icon name="hero-cpu-chip-mini" class="size-3.5 shrink-0" />
                    <span class="truncate">{settings_label(task.session)}</span>
                  </p>
                </.link>
                <p :if={task.session.pr_url} class="flex border-t border-base-300 py-2 pl-4 pr-3">
                  <.pr_link id={"#{id}-pr"} url={task.session.pr_url} />
                </p>
              </div>
            </div>
          </section>
        </aside>
      </div>
      <.image_viewer />
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("send", %{"message" => %{"body" => body}}, socket) do
    # A browser may send a line break as a carriage return and a line feed.
    # The line breaks inside the message are kept. White space around it is
    # dropped, and white space alone is not a message.
    case body |> String.replace("\r\n", "\n") |> String.trim() do
      "" ->
        {:noreply, socket}

      text ->
        socket =
          case Coordinator.send_message(text, %{device: socket.assigns.current_device.id}) do
            {:ok, _input} -> socket
            {:error, reason} -> put_flash(socket, :error, "Not sent: #{inspect(reason)}")
          end

        {:noreply, socket |> assign(:form, message_form()) |> push_event("composer:clear", %{})}
    end
  end

  def handle_event("new_conversation", _params, socket) do
    socket =
      case Coordinator.restart(%{device: socket.assigns.current_device.id}) do
        {:ok, _session} -> socket
        {:error, reason} -> put_flash(socket, :error, "Not started: #{inspect(reason)}")
      end

    {:noreply, load_coordinator(socket)}
  end

  def handle_event("toggle_archived", _params, socket) do
    show? = not socket.assigns.show_archived?
    tasks = [include_archived: show?] |> Tasks.list_tasks() |> Enum.reverse()

    socket =
      socket
      |> assign(:show_archived?, show?)
      |> stream(:tasks, Enum.map(tasks, &task/1), reset: true)

    {:noreply, socket}
  end

  def handle_event("start_coordinator", _params, socket) do
    socket =
      case Coordinator.ensure_started() do
        {:ok, _session} -> socket
        {:error, reason} -> put_flash(socket, :error, "Not started: #{inspect(reason)}")
      end

    {:noreply, load_coordinator(socket)}
  end

  def handle_event(decision, params, socket) when decision in ["allow", "deny"] do
    socket =
      case answer_permission(decision, params, socket.assigns.current_device) do
        :ok -> socket
        {:error, message} -> put_flash(socket, :error, message)
      end

    {:noreply, load_permissions(socket)}
  end

  @impl true
  def handle_info({:session_event, event}, socket) do
    socket =
      socket
      |> coordinator_event(event)
      |> task_event(event)

    socket =
      if String.starts_with?(event.type, "permission_") or event.type == "status_changed",
        do: load_permissions(socket),
        else: socket

    {:noreply, socket}
  end

  # A new coordinator replaces the conversation; events of the current one
  # add to it.
  defp coordinator_event(socket, %{type: "session_created", payload: %{"kind" => "coordinator"}}),
    do: load_coordinator(socket)

  defp coordinator_event(socket, %{type: "session_created", payload: %{kind: "coordinator"}}),
    do: load_coordinator(socket)

  defp coordinator_event(
         %{assigns: %{coordinator: %Session{id: id}}} = socket,
         %{session_id: id} = event
       ) do
    socket =
      case message(event) do
        nil -> socket
        message -> stream_insert(socket, :messages, message)
      end

    if event.type in ["status_changed", "settings_in_use"],
      do: load_coordinator(socket, false),
      else: socket
  end

  defp coordinator_event(socket, _event), do: socket

  defp task_event(socket, event) do
    case Sessions.get_session(event.session_id) do
      %Session{kind: "coordinator"} ->
        socket

      %Session{status: "archived"} = session ->
        socket =
          if socket.assigns.show_archived?,
            do: stream_insert(socket, :tasks, task(session)),
            else: stream_delete(socket, :tasks, task(session))

        count_tasks(socket)

      %Session{} = session when event.type in ["session_created", "status_changed"] ->
        socket |> stream_insert(:tasks, task(session), at: 0) |> count_tasks()

      # The task stays where it is in the list, with what it now runs with.
      %Session{} = session
      when event.type in ~w(settings_in_use pr_recorded stopped_without_report stalled stall_over
                            turn_failed blocked) ->
        socket |> stream_insert(:tasks, task(session)) |> count_tasks()

      _ ->
        socket
    end
  end

  defp count_tasks(socket), do: count_tasks(socket, Tasks.list_tasks())

  # How many tasks there are, and how many of them wait for someone: for
  # input, or because they stopped without a report or went quiet. The
  # second number is the marker on the button that opens the tasks panel.
  defp count_tasks(socket, tasks) do
    socket
    |> assign(:task_count, length(tasks))
    |> assign(
      :attention_count,
      Enum.count(tasks, &(&1.status == "waiting_input" or &1.attention != nil))
    )
  end

  defp tasks_button_label(0), do: "Tasks"
  defp tasks_button_label(count), do: "Tasks, #{count} waiting for someone"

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

  defp load_coordinator(socket, reset_messages? \\ true) do
    coordinator = Sessions.coordinator()

    socket = assign(socket, :coordinator, coordinator)

    cond do
      not reset_messages? ->
        socket

      coordinator == nil ->
        stream(socket, :messages, [], reset: true)

      true ->
        messages =
          for event <- Sessions.list_events(coordinator.id),
              message = message(event),
              do: message

        stream(socket, :messages, messages, reset: true)
    end
  end

  defp load_permissions(socket) do
    permissions =
      for event <- Sessions.open_permissions() do
        session = Sessions.get_session(event.session_id)
        {event, session_title(session), Joseph.Projects.of(session)}
      end

    assign(socket, :permissions, permissions)
  end

  # The parts of the coordinator's log that are the conversation: what the
  # user sent and what the coordinator said to the user.
  defp message(%{type: "input_queued", sender: "user"} = event),
    do: %{
      id: event.seq,
      who: :user,
      text: payload(event, "body"),
      at: event.inserted_at,
      projects: []
    }

  defp message(%{type: "user_notified"} = event),
    do: %{
      id: event.seq,
      who: :joseph,
      text: payload(event, "message"),
      at: event.inserted_at,
      projects: projects(event)
    }

  defp message(_event), do: nil

  # The projects a message from Joseph is about. A message from before
  # messages carried them has none.
  defp projects(event) do
    case event.payload["projects"] || event.payload[:projects] do
      names when is_list(names) -> Enum.filter(names, &is_binary/1)
      _ -> []
    end
  end

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written.
  defp payload(event, key) do
    event.payload[key] || event.payload[String.to_existing_atom(key)] || ""
  end

  defp task(%Session{} = session) do
    workspace = Workspaces.get(session.workspace_id)

    %{
      session: session,
      workspace: workspace_label(workspace),
      project: Joseph.Projects.of(workspace)
    }
  end

  defp message_form, do: to_form(%{"body" => ""}, as: :message)

  # A button in the conversation's header: a square with an icon on a narrow
  # screen, and the icon with its words from `sm` up.
  defp header_button_class do
    [
      "inline-flex h-9 min-w-9 shrink-0 cursor-pointer items-center justify-center gap-1.5",
      "rounded-md px-2 text-xs whitespace-nowrap text-base-content/60 transition",
      "hover:bg-base-200 hover:text-base-content active:scale-[0.97]",
      "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
    ]
  end
end
