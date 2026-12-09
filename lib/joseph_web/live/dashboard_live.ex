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
      |> assign(:task_count, length(tasks))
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
    <Layouts.app flash={@flash}>
      <div class="grid gap-4 lg:grid-cols-[minmax(0,1fr)_24rem] lg:h-[calc(100dvh-5rem)]">
        <section
          id="conversation"
          class="flex min-h-[60dvh] flex-col overflow-hidden rounded-xl bg-base-100 ring-1 ring-base-300 lg:min-h-0"
        >
          <%!-- On a narrow screen the two buttons are icons only, so that they
          stay on one line. Their names are in aria-label and title. --%>
          <header class="flex h-12 items-center gap-1 border-b border-base-300 pl-4 pr-2">
            <h1 class="sr-only">Conversation with Joseph</h1>
            <.status :if={@coordinator} status={@coordinator.status} />
            <button
              :if={@coordinator}
              type="button"
              id="new-conversation"
              phx-click="new_conversation"
              data-confirm="Start a new conversation? Joseph will not remember this one. Tasks carry on."
              aria-label="New conversation"
              title="New conversation"
              class={["ml-auto", header_button_class()]}
            >
              <.icon name="hero-arrow-path-mini" class="size-5 sm:size-4" />
              <span class="hidden sm:inline">New conversation</span>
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
            class="flex-1 space-y-3 overflow-y-auto px-4 py-4"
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
              <div class={[
                "max-w-[85%] rounded-2xl px-3.5 py-2 text-sm leading-relaxed shadow-xs",
                message.who == :user && "rounded-br-sm bg-primary text-primary-content",
                message.who == :joseph && "rounded-bl-sm bg-base-200"
              ]}>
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
            <textarea
              id="message-body"
              name={@form[:body].name}
              rows="1"
              phx-hook="Composer"
              placeholder="Message Joseph"
              class="max-h-40 min-h-10 flex-1 resize-none rounded-lg bg-base-200 px-3 py-2 text-sm outline-none ring-1 ring-transparent transition focus:bg-base-100 focus:ring-primary"
            >{Phoenix.HTML.Form.normalize_value("textarea", @form[:body].value)}</textarea>
            <.action id="message-send" variant="primary" type="submit" class="h-10">
              <.icon name="hero-paper-airplane" class="size-4" />
              <span class="sr-only sm:not-sr-only">Send</span>
            </.action>
          </.form>
        </section>

        <aside class="flex min-h-0 flex-col gap-4 overflow-y-auto">
          <section :if={@permissions != []} id="permissions" class="space-y-2">
            <h2 class="px-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
              Needs your decision
            </h2>
            <.permission
              :for={{event, name} <- @permissions}
              event={event}
              session_name={name}
            />
          </section>

          <section class="space-y-2">
            <h2 class="flex items-center justify-between px-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
              Tasks <span id="task-count" class="tabular-nums">{@task_count}</span>
            </h2>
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
              <.link
                :for={{id, task} <- @streams.tasks}
                id={id}
                navigate={~p"/sessions/#{task.session.id}"}
                class="group block rounded-xl bg-base-100 p-3 ring-1 ring-base-300 transition hover:-translate-y-px hover:shadow-md hover:ring-primary/40"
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
                  <.status status={task.session.status} />
                </div>
                <p class="mt-1 flex items-center gap-1.5 truncate text-xs text-base-content/60">
                  <.icon name="hero-folder-mini" class="size-3.5 shrink-0" />
                  <span class="truncate">{task.workspace || "no workspace"}</span>
                  <.clock id={"#{id}-at"} at={task.session.created_at} class="ml-auto shrink-0" />
                </p>
              </.link>
            </div>
          </section>
        </aside>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("send", %{"message" => %{"body" => body}}, socket) do
    case String.trim(body) do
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

    if event.type == "status_changed", do: load_coordinator(socket, false), else: socket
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

      _ ->
        socket
    end
  end

  defp count_tasks(socket), do: assign(socket, :task_count, length(Tasks.list_tasks()))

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
        {event, session_title(session)}
      end

    assign(socket, :permissions, permissions)
  end

  # The parts of the coordinator's log that are the conversation: what the
  # user sent and what the coordinator said to the user.
  defp message(%{type: "input_queued", sender: "user"} = event),
    do: %{id: event.seq, who: :user, text: payload(event, "body"), at: event.inserted_at}

  defp message(%{type: "user_notified"} = event),
    do: %{id: event.seq, who: :joseph, text: payload(event, "message"), at: event.inserted_at}

  defp message(_event), do: nil

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written.
  defp payload(event, key) do
    event.payload[key] || event.payload[String.to_existing_atom(key)] || ""
  end

  defp task(%Session{} = session) do
    %{session: session, workspace: workspace_label(Workspaces.get(session.workspace_id))}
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
