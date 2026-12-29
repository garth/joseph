defmodule JosephWeb.SessionLive do
  @moduledoc """
  One session: its terminal, its log, the files its agent has put out,
  anything it is waiting to be allowed to do, and a way to send it a message, cancel it or archive it.
  """

  use JosephWeb, :live_view

  import JosephWeb.AttachmentComponents
  import JosephWeb.ComposerComponents

  alias Joseph.Messages
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Icons
  alias Joseph.Workspaces.Workspace
  alias JosephWeb.AttachmentUploads
  alias JosephWeb.TerminalChannel
  alias JosephWeb.TerminalComponents

  # Statuses in which the agent has a terminal to attach to.
  @live ~w(starting running waiting_input idle)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Session{} = session <- Sessions.get_session(id) do
      events =
        if connected?(socket) do
          {:ok, events} = Sessions.subscribe(id)
          Icons.subscribe()
          events
        else
          Sessions.list_events(id)
        end

      socket =
        socket
        |> assign(:page_title, session_title(session))
        |> assign(:terminal_token, TerminalChannel.token(id, socket.assigns.current_device.id))
        |> assign(:form, message_form())
        |> assign(:last_seq, events |> Enum.map(& &1.seq) |> Enum.max(fn -> 0 end))
        |> assign(:names, Messages.sender_names(Enum.flat_map(events, &named/1)))
        |> stream_configure(:events, dom_id: &"event-#{&1.seq}")
        |> stream(:events, events)
        |> load(session)
        |> AttachmentUploads.init()

      {:ok, socket}
    else
      _ ->
        {:ok,
         socket |> put_flash(:error, "There is no such session.") |> push_navigate(to: ~p"/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="space-y-4">
        <%!-- The header is a card of glass: the name and the buttons, then
        the workspace, the times and the pull request. A task with a topic
        has the topic's colour down its left edge, as its card has, and the
        topics are named under the status. --%>
        <header
          id="session-header"
          data-colour={@colour}
          title={topic_title(@topics)}
          style={topic_bar_style(@colour)}
          class={[
            "glass glass-card space-y-2.5 py-3.5 pr-3.5",
            if(@colour, do: "topic-bar pl-5", else: "pl-3.5")
          ]}
        >
          <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
            <.link
              navigate={~p"/"}
              id="back-link"
              class="glass-btn glass-btn-quiet glass-btn-icon -ml-1.5 shrink-0"
            >
              <.icon name="hero-arrow-left-mini" class="size-5" />
              <span class="sr-only">Back to the dashboard</span>
            </.link>
            <h1 class="flex min-w-0 flex-[1_1_8rem] items-start gap-2 text-lg font-bold tracking-tight [overflow-wrap:anywhere]">
              <.workspace_icon
                :if={@workspace_icon}
                id="session-icon"
                src={@workspace_icon}
                fallback="hero-folder-mini"
                class="mt-[0.1875rem] size-5"
              />
              <span class="min-w-0">{session_title(@session)}</span>
            </h1>

            <div class="ml-auto flex items-center gap-2">
              <.action
                :if={@session.status not in ~w(completed failed cancelled archived)}
                id="cancel-session"
                variant="danger"
                phx-click="cancel"
                data-confirm="Cancel this session?"
                data-confirm-detail="Its agent will be stopped."
                data-confirm-action="Cancel session"
                data-confirm-dismiss="Keep it running"
                data-confirm-tone="danger"
              >
                <.icon name="hero-stop-mini" class="size-4" /> Cancel
              </.action>
              <.action
                :if={@session.status in ~w(completed failed cancelled)}
                id="archive-session"
                phx-click="archive"
                data-confirm="Archive this session?"
                data-confirm-detail={archive_detail(@session, @workspace)}
                data-confirm-action="Archive"
              >
                <.icon name="hero-archive-box-mini" class="size-4" /> Archive
              </.action>
            </div>
          </div>

          <p class="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-xs text-ink-muted">
            <.status
              status={@session.status}
              attention={@session.attention}
              wait_for={@session.wait_for}
            />
            <span>
              {session_kind(@session)}
              <span :if={@session.harness} id="session-settings">
                {if session_kind(@session), do: " · "}{settings_label(@session)}
              </span>
            </span>
          </p>

          <p
            :if={@colour}
            id="session-topics"
            class="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-xs font-medium text-ink-muted"
          >
            <span class="sr-only">Topics:</span>
            <.topic_tag :for={topic <- @topics} topic={topic} />
          </p>

          <p
            :if={@workspace}
            id="workspace"
            class="flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-ink-muted"
          >
            <.workspace_icon
              id="workspace-icon"
              src={@workspace_icon}
              fallback="hero-folder-mini"
              class="size-4"
            />
            <span class="font-semibold text-ink">{workspace_label(@workspace)}</span>
            <code
              :if={@workspace.path}
              class="rounded-md bg-well px-1.5 py-0.5 text-ink [overflow-wrap:anywhere]"
            >
              {@workspace.path}
            </code>
            <span :if={@workspace.path && @workspace.removed_at} class="text-warning">removed</span>
            <.code_link id="workspace-code" href={@code} />
          </p>

          <%!-- The start, the end and the time between them, written out so
          that they can be read without a pointer. The time is time on the
          clock: waiting for input and sitting idle count. --%>
          <p
            id="session-times"
            class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-ink-muted"
          >
            <.icon name="hero-clock-mini" class="size-4" />
            <%= if @session.started_at do %>
              <span>Started <.clock id="session-started-at" at={@session.started_at} full /></span>
              <span :if={queued_for(@session)} id="session-queued-for">
                queued for {duration_label(queued_for(@session))}
              </span>
            <% else %>
              <span>Created <.clock id="session-created-at" at={@session.created_at} full /></span>
            <% end %>
            <span :if={@session.ended_at}>
              Ended <.clock id="session-ended-at" at={@session.ended_at} full />
            </span>
            <%= cond do %>
              <% @session.started_at -> %>
                <span>
                  {if @session.ended_at, do: "Took", else: "Running for"}
                  <.elapsed
                    id="session-elapsed"
                    from={@session.started_at}
                    to={@session.ended_at}
                    class="font-semibold text-ink"
                  />
                </span>
              <% @session.ended_at -> %>
                <span id="session-never-started">never started</span>
              <% true -> %>
                <span id="session-waiting">waiting to start</span>
            <% end %>
          </p>

          <.sandbox_mark id="session-sandbox" session={@session} rule />

          <p :if={@session.pr_url} class="flex">
            <.pr_link id="pull-request" url={@session.pr_url} />
          </p>
        </header>

        <.progress_note
          :if={@note}
          id="progress-note"
          note={@note}
          class="glass glass-thin rounded-2xl p-3"
        />
        <%!-- A pill of glass of its own, so the line is not on the bare page. --%>
        <.no_note_line
          :if={@quiet_since && no_note_after()}
          id="no-note"
          since={@quiet_since}
          show_after={no_note_after()}
          class="glass-strip min-h-8 w-fit justify-start gap-1.5 pr-3 normal-case tracking-normal"
        />

        <section
          :if={
            @session.attention not in [
              nil,
              "awaiting_peer",
              "waiting",
              "message_unconfirmed",
              "message_waiting"
            ]
          }
          id="attention"
          role="status"
          class="glass glass-card glass-warm p-3.5 text-sm"
        >
          <p class="flex items-center gap-2 font-semibold text-warning">
            <.icon name="hero-exclamation-triangle-mini" class="size-4 shrink-0" />
            {attention_heading(@session.attention)}
          </p>
          <p class="mt-1 text-ink">{attention_advice(@session.attention)}</p>
          <pre
            :if={@attention_message}
            id="attention-message"
            class="mt-2 max-h-64 overflow-auto whitespace-pre-wrap rounded-xl bg-well p-2.5 text-xs text-ink inset-shadow-xs"
          >{@attention_message}</pre>
        </section>

        <%!-- A task that waits for something it named that is not a person. --%>
        <section :if={@wait} id="task-wait" role="status" class="glass glass-card p-3.5">
          <.task_wait id="task-wait-line" wait={@wait} class="text-sm text-ink" />
          <p class="mt-1 text-sm text-ink-muted">
            Nothing is needed from you. A message to the task ends the wait.
          </p>
        </section>

        <%!-- A task that waits for its harness's usage limit to reset. --%>
        <section
          :if={@session.wait_for}
          id="reset-wait"
          role="status"
          class="glass glass-card flex flex-wrap items-center gap-x-4 gap-y-2 p-3.5"
        >
          <.reset_wait
            id="reset-wait-line"
            session={@session}
            class="min-w-0 flex-1 text-sm text-ink"
          />
          <.action id="cancel-reset-wait" phx-click="cancel_wait">
            {if @session.status == "queued", do: "Start now", else: "Leave it stopped"}
          </.action>
        </section>

        <.message_status
          unconfirmed?={@unconfirmed != nil}
          waiting?={@waiting != nil}
          who={agent_name(@session)}
        />
        <.unconfirmed_message
          :if={@unconfirmed}
          input={elem(@unconfirmed, 0)}
          hold={elem(@unconfirmed, 1)}
          who={agent_name(@session)}
        />
        <.waiting_message
          :if={@waiting}
          session={@session}
          waiting={@waiting}
          who={agent_name(@session)}
        />

        <%!-- The tasks Joseph linked this one to, which it can message. --%>
        <section :if={@peers != []} id="peers" class="glass glass-card p-3.5 text-sm">
          <h2 class="font-semibold">Peers</h2>
          <p
            :if={@session.attention == "awaiting_peer"}
            id="awaiting-peer"
            class="mt-1 text-ink-muted"
          >
            Waiting for a reply from a peer. The reply starts its next turn.
          </p>
          <ul class="mt-2 space-y-2.5">
            <li :for={peer <- @peers} id={"peer-#{peer.id}"} data-ended={peer.ended}>
              <p class="flex flex-wrap items-baseline gap-x-2">
                <.link
                  navigate={~p"/sessions/#{peer.peer.id}"}
                  class="font-semibold underline decoration-ink-faint underline-offset-2"
                >{peer.peer.name || "Unnamed task"}</.link>
                <span class="text-ink-faint">{peer_where(peer.workspace)}</span>
                <span class="text-ink-faint">{peer.peer.status}</span>
              </p>
              <p class="text-ink-muted">{peer.purpose}</p>
              <p :if={peer.ended} class="text-ink-faint">Link ended: {peer.ended}</p>
              <p :if={peer.chains != []} class="mt-0.5 flex flex-wrap gap-1.5 text-xs">
                <span
                  :for={chain <- peer.chains}
                  id={"peer-#{peer.id}-#{chain.chain}"}
                  data-status={chain.status}
                  data-tone={chain.status == "paused" && "warning"}
                  title={chain_title(chain)}
                  class="glass-chip"
                >
                  {chain.chain} · {Joseph.Tasks.count(chain.hops, "hop")} · {chain.status}
                </span>
              </p>
            </li>
          </ul>
        </section>

        <section :if={@permissions != []} id="permissions" class="space-y-2">
          <.permission :for={event <- @permissions} event={event} views={@permission_views} />
        </section>

        <div class="grid gap-4 xl:grid-cols-[minmax(0,1fr)_26rem]">
          <%!-- Files dropped on the terminal or the message box are attached
          to the message being written. --%>
          <section
            id="session-main"
            phx-drop-target={@accepts_input? && @uploads.attachments.ref}
            data-drop-label="Drop files to attach them"
            class={["min-w-0 space-y-4", @accepts_input? && "attach-drop"]}
          >
            <%!-- The terminal stays Catppuccin Mocha in both themes, so it is
            smoked glass: nearly opaque, and dark whatever the device says. --%>
            <div
              :if={@terminal?}
              id={"terminal-#{@session.id}"}
              phx-hook="Terminal"
              phx-update="ignore"
              data-topic={"terminal:#{@session.id}"}
              data-token={@terminal_token}
              data-terminal
              class="glass glass-thick glass-smoked overflow-clip"
            >
              <div class="flex items-center gap-2 border-b border-white/10 py-1.5 pl-4 pr-2 text-xs text-[#a6adc8]">
                <span data-terminal-state class="flex items-center gap-1.5">Connecting</span>
                <span data-terminal-size class="tabular-nums text-[#9399b2]"></span>
                <div class="ml-auto flex items-center gap-1.5">
                  <%!-- Icons alone. The Terminal hook swaps the copy icon
                  and its name: a dot while a copy waits for a press ("Copy
                  ready"), and a tick for a moment once it is done. --%>
                  <button
                    type="button"
                    id="terminal-copy"
                    data-terminal-copy
                    aria-label="Copy"
                    title="Copy what the program copied, or the selection, or the screen"
                    class={terminal_icon_button_class()}
                  >
                    <.icon name="hero-document-duplicate" class="size-4.5" />
                    <span
                      data-terminal-copy-ready
                      hidden
                      aria-hidden="true"
                      class="absolute right-1 top-1 size-2 rounded-full bg-[#b4a6fa] ring-2 ring-[#1e1e2e]"
                    />
                  </button>
                  <button
                    type="button"
                    id="terminal-paste"
                    data-terminal-paste
                    aria-label="Paste"
                    title="Paste the clipboard into the terminal"
                    class={terminal_icon_button_class()}
                  >
                    <.icon name="hero-clipboard" class="size-4.5" />
                  </button>
                  <%!-- Shown by the Terminal hook only while another window is attached. --%>
                  <button
                    type="button"
                    data-terminal-control
                    hidden
                    class="glass-btn min-h-8 px-3 text-xs"
                  >
                    Take control
                  </button>
                </div>
              </div>
              <div data-terminal-screen class="h-[32rem] overflow-auto p-2"></div>
              <TerminalComponents.terminal_keys />
            </div>
            <div
              :if={not @terminal?}
              id="terminal-none"
              class="glass glass-thin p-8 text-center text-sm text-ink-muted"
            >
              No terminal: the session's agent is not running.
            </div>

            <%!-- The message box and what it says of itself, on one sheet of
            glass. --%>
            <div
              :if={@session.status not in ~w(completed failed cancelled archived)}
              class="glass space-y-2 p-2.5"
            >
              <.composer
                id="input"
                form={@form}
                upload={@uploads.attachments}
                notice={@attachment_notice}
                unconfirmed={@unconfirmed_files}
                session={@session.id}
                data-keep={"joseph:input:#{@session.id}"}
                aria-label="Message to the agent"
                aria-describedby="input-help"
                placeholder="Message the agent: logged, and delivered when it is ready"
              />
              <p id="input-help" class="px-1.5 pb-0.5 text-xs text-ink-muted">
                A message here is queued, recorded in the log and dropped only if you say so. Typing in the terminal goes straight to the program as keystrokes and is not recorded.
              </p>
            </div>
            <.attach_form
              :if={@accepts_input?}
              id="attach-form"
              upload={@uploads.attachments}
              box="input-body"
            />
          </section>

          <section class="min-w-0 space-y-4">
            <div id="files">
              <h2 class="glass-strip mb-2">
                Files
                <span class="flex items-center">
                  <button
                    :if={@files != []}
                    type="button"
                    id="files-delete"
                    phx-click="delete_files"
                    data-confirm="Delete every file this task has put out?"
                    data-confirm-detail="Pictures and links to them in the conversation will stop working."
                    data-confirm-action="Delete files"
                    data-confirm-tone="danger"
                    class="glass-btn glass-btn-quiet glass-btn-icon min-h-8 w-8 hover:text-error"
                  >
                    <.icon name="hero-trash-mini" class="size-4" />
                    <span class="sr-only">Delete the files</span>
                  </button>
                  <button
                    type="button"
                    id="files-refresh"
                    phx-click="refresh_files"
                    class="glass-btn glass-btn-quiet glass-btn-icon min-h-8 w-8"
                  >
                    <.icon name="hero-arrow-path-mini" class="size-4" />
                    <span class="sr-only">Look again</span>
                  </button>
                </span>
              </h2>
              <p
                :if={@files == []}
                id="files-empty"
                class="glass glass-card glass-thin p-4 text-center text-xs text-ink-muted"
              >
                Nothing yet. What the agent puts out for you to open appears here.
              </p>
              <ul :if={@files != []} class="glass glass-card space-y-0.5 p-1.5">
                <li :for={file <- @files}>
                  <%!-- A Markdown document opens in the document viewer (the
                  MarkdownViewer hook takes a plain click); anything else, and
                  a document on a click the hook leaves alone, in a new tab. --%>
                  <a
                    href={Joseph.Files.route(@session.id, file.path)}
                    target="_blank"
                    rel="noopener"
                    class={[
                      "flex items-center gap-2 rounded-xl px-2.5 py-2 text-xs transition hover:bg-fill",
                      JosephWeb.Markdown.document?(file.path) && "file-markdown"
                    ]}
                    aria-haspopup={JosephWeb.Markdown.document?(file.path) && "dialog"}
                  >
                    <.icon
                      name={
                        if(JosephWeb.Markdown.document?(file.path),
                          do: "hero-document-text-mini",
                          else: "hero-document-mini"
                        )
                      }
                      class="size-4 shrink-0 text-ink-faint"
                    />
                    <span class="truncate font-semibold">{file.path}</span>
                    <span class="ml-auto shrink-0 tabular-nums text-ink-faint">
                      {file_size(file.size)}
                    </span>
                  </a>
                </li>
              </ul>
            </div>

            <div>
              <h2 class="glass-strip mb-2">Log</h2>
              <%!-- The list scrolls inside the glass, so the glass keeps its edge. --%>
              <div class="glass glass-card overflow-hidden">
                <ol
                  id="events"
                  phx-update="stream"
                  phx-hook="ScrollBottom"
                  data-jump="events-jump"
                  tabindex="-1"
                  class="max-h-[40rem] space-y-0.5 overflow-y-auto p-1.5 outline-none"
                >
                  <li
                    :for={{id, event} <- @streams.events}
                    id={id}
                    class="rounded-xl px-2.5 py-1.5 text-xs transition hover:bg-fill"
                  >
                    <div class="flex items-baseline gap-2">
                      <span class="w-7 shrink-0 text-right tabular-nums text-ink-faint">
                        {event.seq}
                      </span>
                      <.icon
                        :if={important?(event)}
                        name="hero-flag-mini"
                        class="size-3.5 shrink-0 self-center text-warning"
                      />
                      <span class="font-semibold">
                        <%= case peer_title(event, @names) do %>
                          <% {words, %{id: peer_id} = peer} -> %>
                            {words}
                            <.link
                              navigate={~p"/sessions/#{peer_id}"}
                              id={"#{id}-peer"}
                              class="underline decoration-ink-faint underline-offset-2"
                            >{peer.name}</.link>
                          <% nil -> %>
                            {event_title(event)}
                        <% end %>
                      </span>
                      <.clock
                        id={"#{id}-at"}
                        at={event.inserted_at}
                        class="ml-auto shrink-0 text-ink-faint"
                      />
                    </div>
                    <p
                      :if={detail = event_detail(event)}
                      class="ml-9 mt-0.5 whitespace-pre-wrap break-words text-ink-muted"
                      phx-no-format
                    >{linkify(detail)}</p>
                    <div :if={event.type == "permission_requested"} class="ml-9 mt-1">
                      <JosephWeb.PermissionComponents.record
                        id={"#{id}-request"}
                        request={request_fields(event)}
                      />
                    </div>
                  </li>
                </ol>
              </div>
              <.jump_to_end id="events-jump" label="Go to the end of the log" />
            </div>
          </section>
        </div>
      </div>
      <.image_viewer />
      <.markdown_viewer />
    </Layouts.app>
    """
  end

  # The terminal bar's icon buttons: 32 pixels with a mouse, 44 on a touch
  # screen.
  defp terminal_icon_button_class do
    [
      "glass-btn glass-btn-icon relative min-h-8 w-8",
      "pointer-coarse:min-h-11 pointer-coarse:w-11"
    ]
  end

  @impl true
  def handle_event("send", %{"message" => %{"body" => body} = message}, socket) do
    # White space alone is not a message, unless files are attached to it.
    text = String.trim(body)

    if text == "" and not AttachmentUploads.pending?(socket) do
      {:noreply, socket}
    else
      id = socket.assigns.session.id
      device = socket.assigns.current_device.id
      key = message_key(message)

      send = fn attachments ->
        Sessions.send_input(id, %{
          body: text,
          sender: "user",
          device: device,
          idempotency_key: key,
          attachments: attachments
        })
      end

      case AttachmentUploads.deliver(socket, id, device, key, send) do
        # Nothing was sent, and the box keeps what was typed.
        {:held, socket} ->
          {:noreply, socket}

        {_sent_or_failed, socket} ->
          {:noreply, socket |> assign(:form, message_form()) |> push_event("composer:clear", %{})}
      end
    end
  end

  def handle_event(action, _params, socket) when action in ["cancel", "archive"] do
    id = socket.assigns.session.id
    # One key for each press, so a click that is sent twice acts once.
    device = socket.assigns.current_device.id
    meta = %{sender: "user", device: device, idempotency_key: "#{action}:#{id}"}

    result =
      try do
        if action == "cancel", do: Sessions.cancel(id, meta), else: Sessions.archive(id, meta)
      catch
        :exit, _reason -> {:error, :unavailable}
      end

    socket =
      case result do
        {:ok, session} -> load(socket, session)
        {:error, reason} -> put_flash(socket, :error, archive_failure(action, reason))
      end

    {:noreply, socket}
  end

  # Ends the task's wait for a usage limit to reset: a task that had not
  # started starts now, and one that stopped on the limit stays stopped.
  def handle_event("cancel_wait", _params, socket) do
    id = socket.assigns.session.id
    meta = %{sender: "user", device: socket.assigns.current_device.id}

    try do
      Sessions.limit_wait(id, {:cancel, meta})
    catch
      :exit, _reason -> {:error, :unavailable}
    end

    {:noreply, load(socket, Sessions.get_session(id))}
  end

  def handle_event("delete_files", _params, socket) do
    Joseph.Files.remove(socket.assigns.session.id)
    {:noreply, assign(socket, :files, [])}
  end

  def handle_event("refresh_files", _params, socket) do
    {:noreply, assign(socket, :files, Joseph.Files.list(socket.assigns.session.id))}
  end

  def handle_event(event, params, socket) when event in ["resolve_message", "drop_waiting"] do
    device = socket.assigns.current_device

    result =
      if event == "drop_waiting",
        do: drop_waiting(params, device),
        else: resolve_message(params, device)

    {kind, message} =
      case result do
        {:ok, message} -> {:info, message}
        {:error, message} -> {:error, message}
      end

    {:noreply,
     socket |> put_flash(kind, message) |> load(Sessions.get_session(socket.assigns.session.id))}
  end

  def handle_event(decision, params, socket) when decision in ["allow", "deny"] do
    socket =
      case answer_permission(decision, params, socket.assigns.current_device) do
        :ok -> socket
        {:error, message} -> put_flash(socket, :error, message)
      end

    {:noreply, load(socket, socket.assigns.session)}
  end

  @impl true
  def handle_info({:workspace_icon, _kind, _name}, socket) do
    send_update(JosephWeb.WorkspacesComponent, id: "workspaces-menu", icon_changed: true)
    {:noreply, assign_workspace(socket, socket.assigns.workspace)}
  end

  def handle_info({:session_event, %{seq: seq} = event}, socket) do
    # An event written while the page was subscribing can arrive twice.
    if seq > socket.assigns.last_seq do
      socket =
        socket
        |> assign(:last_seq, seq)
        |> add_names(event)
        |> stream_insert(:events, event)
        |> load(Sessions.get_session(event.session_id))

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # A wait in the queue is only worth a mention when it was a real wait:
  # a task that starts at once still starts a moment after it is created.
  @queued_worth_saying 5

  defp queued_for(%Session{} = session) do
    case Session.queued_for(session) do
      seconds when is_integer(seconds) and seconds > @queued_worth_saying -> seconds
      _ -> nil
    end
  end

  # The link that opens the task's workspace in the editor. There is none
  # without an editor, for a task with no workspace folder (type `none`),
  # or once the folder has been removed or is no longer one the editor
  # may open (`Joseph.Editor.resolve/1` checks the disk).
  defp assign_code(socket) do
    code =
      case socket.assigns.workspace do
        %Workspace{type: type, removed_at: nil} = workspace when type != "none" ->
          with true <- Joseph.Editor.enabled?(),
               {:ok, _folder} <- Joseph.Editor.resolve({:workspace, workspace.id}) do
            Joseph.Editor.link(workspace)
          else
            _ -> nil
          end

        _ ->
          nil
      end

    assign(socket, :code, code)
  end

  defp load(socket, %Session{} = session) do
    permissions = Sessions.open_permissions(session.id)
    known = socket.assigns[:permission_views] || %{}

    socket
    |> assign(:session, session)
    |> assign(:terminal?, session.status in @live and session.harness != nil)
    |> assign(:accepts_input?, session.status not in ~w(completed failed cancelled archived))
    |> assign(:attention_message, attention_message(session))
    |> assign(:wait, Sessions.waits([session])[session.id])
    |> assign(:note, latest_note(session))
    |> assign(:quiet_since, session_quiet_since(session))
    |> assign_workspace(Workspaces.get(session.workspace_id))
    |> assign_code()
    |> assign_topics(session)
    |> assign(:permissions, permissions)
    |> assign(:permission_views, JosephWeb.PermissionComponents.views(permissions, known))
    |> assign(:unconfirmed, Sessions.unconfirmed_input(session.id))
    |> assign(:waiting, Sessions.waiting_message(session))
    |> assign(:peers, Messages.page_links(session.id))
    |> assign(:files, Joseph.Files.list(session.id))
  end

  # The task's workspace, and the icon of its project where it has one.
  defp assign_workspace(socket, workspace) do
    socket
    |> assign(:workspace, workspace)
    |> assign(:workspace_icon, workspace && Icons.url_for(workspace))
  end

  # The task's topics, with the colours the conversation in use gives them.
  defp assign_topics(socket, %Session{id: id}) do
    conversation =
      case Sessions.coordinator() do
        %Session{id: conversation} -> conversation
        nil -> nil
      end

    topics = [id] |> Joseph.Topics.of_tasks(conversation) |> Map.get(id, [])

    socket
    |> assign(:topics, topics)
    |> assign(:colour, Joseph.Topics.colour(topics))
  end

  # What the cards about its messages call the session's agent.
  defp agent_name(%Session{kind: "coordinator"}), do: "Joseph"
  defp agent_name(_session), do: "the task"

  # The latest progress note of a session that is still open.
  defp latest_note(%Session{id: id} = session) do
    note = Sessions.latest_progress([id])[id]
    if progress_note?(session, note), do: note
  end

  # When a session in a turn was last heard of, for the line that says it
  # has gone a while with no progress note.
  defp session_quiet_since(%Session{id: id, status: "running"} = session) do
    quiet_since(session, Sessions.latest_progress([id])[id], Sessions.turns_began([id])[id])
  end

  defp session_quiet_since(_session), do: nil

  # What a worker that stopped without a report wrote last, which is what
  # the person looking at it most wants to read.
  defp attention_message(%Session{attention: "stopped_without_report", id: id}) do
    id
    |> Sessions.recent_events(20)
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: "stopped_without_report"} = event -> get(event, "last_message")
      _ -> nil
    end)
  end

  # The error a turn ended in.
  defp attention_message(%Session{attention: "turn_failed", id: id}) do
    last_event(id, "turn_failed", fn event ->
      [get(event, "error"), get(event, "message")] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
    end)
  end

  # The end of the agent's screen, where the prompt it waits at is.
  defp attention_message(%Session{attention: "blocked", id: id}) do
    last_event(id, "blocked", fn event -> get(event, "screen") || get(event, "message") end)
  end

  defp attention_message(_session), do: nil

  defp last_event(id, type, fun) do
    id
    |> Sessions.recent_events(20)
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: ^type} = event -> fun.(event)
      _ -> nil
    end)
  end

  defp attention_heading("stopped_without_report"), do: "Stopped without a report"
  defp attention_heading("stalled"), do: "Running, but gone quiet"
  defp attention_heading("turn_failed"), do: "Stopped on an error"
  defp attention_heading("blocked"), do: "Waiting at a prompt in its terminal"
  defp attention_heading("peer_no_reply"), do: "No reply from its peer"
  defp attention_heading(_attention), do: "Needs a look"

  defp attention_advice("stopped_without_report"),
    do:
      "The task's turn ended and it neither asked for input nor finished. " <>
        "Joseph has been told. The task does nothing until it gets a message."

  defp attention_advice("stalled"),
    do:
      "The task is in a turn, but its log and its terminal have shown nothing new " <>
        "for a long time. It may be stuck at a prompt. Look at the terminal."

  defp attention_advice("turn_failed"),
    do:
      "The task's turn ended in an error, so it reported nothing. Joseph has been told. " <>
        "The task does nothing until it gets a message, and a message makes it try again."

  defp attention_advice("blocked"),
    do:
      "The task's agent put up a prompt that only someone at its terminal can answer. " <>
        "Joseph has been told. Answer it in the terminal. This note stays until the turn " <>
        "ends, even after the prompt has been answered."

  defp attention_advice("peer_no_reply"),
    do:
      "The task sent another task a question and stopped to wait for the reply, which " <>
        "did not come in time. Joseph has been told. The task does nothing until it gets " <>
        "a message."

  defp attention_advice(_attention), do: nil

  # The kind of session, shown before its harness, model and effort. The
  # kind of Joseph's own session is left out, because the heading already
  # says it is Joseph.
  defp session_kind(%Session{kind: "coordinator"}), do: nil
  defp session_kind(%Session{kind: kind}), do: kind

  defp file_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp file_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} kB"
  defp file_size(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  defp message_form, do: to_form(%{"body" => ""}, as: :message)

  ## How an event reads in the log

  # A progress note the worker marked as important.
  defp important?(%{type: "progress"} = event), do: get(event, "important") in [true, "true"]
  defp important?(_event), do: false

  defp event_title(%{type: "status_changed"} = event), do: "Status: #{get(event, "to")}"

  defp event_title(%{type: "input_queued", payload: %{"reaction" => %{}}}),
    do: "Reaction from the user"

  defp event_title(%{type: "input_queued"} = event), do: "Message from #{who(event.sender)}"
  defp event_title(%{type: "reacted_to_user"}), do: "Reacted to the user's message"
  defp event_title(%{type: "input_sent"}), do: "Message typed in during the turn"
  defp event_title(%{type: "input_held"}), do: "Message waiting"
  defp event_title(%{type: "input_undelivered"}), do: "Message not delivered"

  defp event_title(%{type: "input_requeued", payload: %{"reason" => "send_again"}}),
    do: "Message to be sent again"

  defp event_title(%{type: "input_requeued"}), do: "Message queued again"
  defp event_title(%{type: "input_unconfirmed"}), do: "Message may not have arrived"
  defp event_title(%{type: "input_waiting"}), do: "Still waiting"
  defp event_title(%{type: "input_wait_over"}), do: "No longer waiting"
  defp event_title(%{type: "input_dropped"}), do: "Message dropped, though it may have arrived"
  defp event_title(%{type: "user_notified"}), do: "Said to the user"
  defp event_title(%{type: "policy_decision"} = event), do: "Policy: #{get(event, "decision")}"

  defp event_title(%{type: "permission_requested"} = event),
    do: "Asked to use #{get(event, "tool_name")}"

  defp event_title(%{type: "permission_answered"} = event),
    do: "Permission: #{get(event, "behavior")}"

  defp event_title(%{type: "unapproved_call"}), do: "Connector call not as you allowed it"
  defp event_title(%{type: "pr_recorded"}), do: "Pull request"

  defp event_title(%{type: "progress"} = event),
    do: if(important?(event), do: "Important progress note", else: "Progress note")

  defp event_title(%{type: "progress_reminded"}), do: "Reminded to write a progress note"
  defp event_title(%{type: "no_progress"}), do: "Reported: no progress note"
  defp event_title(%{type: "progress_relayed"}), do: "Progress notes passed on"

  defp event_title(%{type: "completion_refused"} = event) do
    case get(event, "reason") do
      "work_not_saved" -> "Completion refused: work not committed and pushed"
      "unread_input" -> "Completion refused: unread messages"
      _ -> "Completion refused"
    end
  end

  defp event_title(%{type: "message_sent"}), do: "Message to a peer"
  defp event_title(%{type: "peer_linked"}), do: "Linked to a peer"
  defp event_title(%{type: "peer_unlinked"}), do: "Link to a peer ended"
  defp event_title(%{type: "wait_declared"}), do: "Waits for something"
  defp event_title(%{type: "wait_started"}), do: "Waiting"
  defp event_title(%{type: "wait_over"}), do: "Time to look again"
  defp event_title(%{type: "still_waiting"}), do: "Still waiting"
  defp event_title(%{type: "peer_wait_over"}), do: "No reply from its peer in time"
  defp event_title(%{type: "peer_link_refused"}), do: "A peer could not be linked"

  defp event_title(%{type: "limit_wait", payload: %{"action" => "cancelled"}}),
    do: "No longer waits for the usage limit"

  defp event_title(%{type: "limit_wait"}), do: "Waits for the usage limit to reset"
  defp event_title(%{type: "limit_resumed"}), do: "The usage limit has reset"
  defp event_title(%{type: type}), do: type |> String.replace("_", " ") |> String.capitalize()

  defp event_detail(%{type: "status_changed"} = event), do: get(event, "reason")

  defp event_detail(%{type: type} = event) when type in ~w(progress_reminded no_progress) do
    case get(event, "minutes") do
      minutes when is_integer(minutes) -> "#{minutes} min with no note"
      _ -> nil
    end
  end

  defp event_detail(%{type: type} = event)
       when type in ~w(input_queued input_sent input_undelivered input_unconfirmed),
       do: get(event, "body")

  # An input that was delivered when the turn ended has no body here: the
  # event that says it was typed in has it.
  defp event_detail(%{type: "input_delivered"} = event),
    do: get(event, "body") || get(event, "reason")

  defp event_detail(%{type: type} = event) when type in ~w(input_held input_requeued),
    do: get(event, "reason")

  defp event_detail(%{type: "input_waiting"} = event), do: waiting_reason(get(event, "reason"))
  defp event_detail(%{type: "user_notified"} = event), do: get(event, "message")

  defp event_detail(%{type: "reacted_to_user"} = event),
    do: "#{get(event, "emoji")} on: #{get(event, "quote")}"

  defp event_detail(%{type: "progress"} = event), do: get(event, "message")
  defp event_detail(%{type: "input_requested"} = event), do: get(event, "question")
  defp event_detail(%{type: "policy_decision"} = event), do: get(event, "rule")

  defp event_detail(%{type: type} = event)
       when type in ~w(task_failed harness_error crash_loop workspace_kept files_kept workspace_not_ready permission_expired),
       do: get(event, "reason")

  defp event_detail(%{type: type} = event) when type in ~w(workspace_removed workspace_prepared),
    do: get(event, "path")

  defp event_detail(%{type: "pr_recorded"} = event), do: get(event, "pr_url")

  defp event_detail(%{type: "completion_refused"} = event) do
    [{get(event, "uncommitted"), "file"}, {get(event, "unpushed"), "commit"}]
    |> Enum.filter(fn {count, _noun} -> is_integer(count) and count > 0 end)
    |> Enum.map_join(", ", fn
      {count, "file"} -> "#{Joseph.Tasks.count(count, "file")} not committed"
      {count, "commit"} -> "#{Joseph.Tasks.count(count, "commit")} not pushed"
    end)
  end

  defp event_detail(%{type: "task_completed"} = event) do
    [
      get(event, "outcome"),
      get(event, "pr_url") && "Pull request: #{get(event, "pr_url")}",
      list("Changed", get(event, "changes")),
      list("Artefacts", get(event, "artefacts")),
      list("Needs attention", get(event, "needs_attention"))
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp event_detail(%{type: "artefacts_stored"} = event) do
    with [_ | _] = entries <- get(event, "not_copied") do
      list("Could not be copied", Enum.map(entries, &"#{&1["path"]} (#{&1["reason"]})"))
    end
  end

  defp event_detail(%{type: "permission_answered"} = event), do: get(event, "message")

  defp event_detail(%{type: "unapproved_call"} = event) do
    fault =
      case get(event, "fault") do
        "changed" -> "What was sent isn't what you allowed."
        "refused" -> "The call was made, though it wasn't allowed."
        _not_asked -> "The call was made, and you weren't asked."
      end

    failed =
      get(event, "failed") && "The tool answered with an error, so it may have done nothing."

    [get(event, "tool"), fault, failed] |> Enum.filter(&is_binary/1) |> Enum.join("\n")
  end

  defp event_detail(%{type: "limit_wait"} = event) do
    case get(event, "action") do
      "cancelled" ->
        "Ended by #{who(get(event, "sender"))}."

      _waiting ->
        basis =
          case get(event, "basis") do
            "error" -> "the time the error gave"
            "usage" -> "the usage figures"
            _assumed -> "a guess, since no reset time is known"
          end

        "#{get(event, "harness")}, until #{utc(get(event, "until"))}, from #{basis}."
    end
  end

  defp event_detail(%{type: "wait_declared"} = event) do
    wait = Sessions.wait(event)
    "Waits for #{wait.reason}, looks again by #{utc(wait.until)}."
  end

  defp event_detail(%{type: "wait_over"}), do: "The server told the task to look again."

  defp event_detail(%{type: "still_waiting"} = event),
    do: "Joseph was told that the task has waited for #{get(event, "hours")} hours in all."

  defp event_detail(%{type: "limit_resumed"}), do: "The task was told to carry on, or started."
  defp event_detail(%{type: "harness_started"} = event), do: get(event, "native_session_id")

  defp event_detail(%{type: "settings_in_use"} = event) do
    [{"model", get(event, "model")}, {"effort", get(event, "effort")}]
    |> Enum.reject(fn {_what, value} -> value in [nil, ""] end)
    |> Enum.map_join(" · ", fn {what, value} -> "#{what} #{value}" end)
  end

  defp event_detail(%{type: "stopped_without_report"} = event) do
    action =
      case get(event, "action") do
        "reminded" -> "The task was reminded to use its tools."
        "reported" -> "Reported upstream."
        _ -> "Already reported, so only written down."
      end

    [action, get(event, "last_message")] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  defp event_detail(%{type: "turn_failed"} = event) do
    action =
      case get(event, "action") do
        "waiting" -> "A usage limit ended the turn. The task waits for it to reset."
        "reported" -> "The turn ended in an error. Reported upstream."
        _noted -> "The turn ended in an error again. Already reported, so only written down."
      end

    [action, get(event, "error"), get(event, "message")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp event_detail(%{type: "blocked"} = event) do
    ["Waiting at a prompt in the terminal. Reported upstream.", get(event, "message")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp event_detail(%{type: "stalled"} = event) do
    "Nothing new for #{get(event, "quiet_minutes")} minutes." <>
      if(get(event, "reported"), do: " Reported upstream.", else: "")
  end

  defp event_detail(%{type: "message_sent"} = event) do
    held =
      case get(event, "held") do
        nil -> nil
        "open_question" -> "Held: the peer waits for the answer to its own question."
        reason -> "Held: #{reason}."
      end

    [held, get(event, "body")] |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  defp event_detail(%{type: "peer_linked"} = event) do
    case get(event, "peer") do
      %{"name" => name} -> "#{name}: #{get(event, "purpose")}"
      _ -> get(event, "purpose")
    end
  end

  defp event_detail(%{type: "peer_unlinked"} = event), do: get(event, "reason")

  defp event_detail(%{type: "peer_link_refused"} = event),
    do: "#{get(event, "peer")}: #{get(event, "reason")}"

  defp event_detail(%{type: "chain_paused"} = event),
    do:
      "#{get(event, "chain")}: #{get(event, "limit")} (#{get(event, "value")}" <>
        if(get(event, "scope") == "link", do: ", over the whole link)", else: ")")

  defp event_detail(%{type: type} = event) when type in ~w(chain_resumed chain_ended),
    do: [get(event, "chain"), get(event, "reason")] |> Enum.reject(&is_nil/1) |> Enum.join(": ")

  defp event_detail(_event), do: nil

  defp list(_label, items) when items in [nil, []], do: nil
  defp list(label, items), do: "#{label}: " <> Enum.join(items, "; ")

  # Who sent an input or was sent a message, with a link to their task: a
  # peer task, or Joseph.
  defp peer_title(%{type: "input_queued", sender: "session/" <> _ = sender} = event, names) do
    if get(event, "reaction"),
      do: nil,
      else: with(%{} = peer <- names[sender], do: {"Message from", peer})
  end

  defp peer_title(%{type: "message_sent"} = event, names) do
    case get(event, "to") do
      %{"id" => id} -> with(%{} = peer <- names["session/" <> id], do: {"Message to", peer})
      _ -> nil
    end
  end

  defp peer_title(_event, _names), do: nil

  # The senders and receivers an event names, for `peer_title/2`.
  defp named(%{type: "input_queued", sender: "session/" <> _ = sender}), do: [sender]

  defp named(%{type: "message_sent"} = event) do
    case get(event, "to") do
      %{"id" => id} -> ["session/" <> id]
      _ -> []
    end
  end

  defp named(_event), do: []

  defp add_names(socket, event) do
    case Enum.reject(named(event), &Map.has_key?(socket.assigns.names, &1)) do
      [] -> socket
      new -> assign(socket, :names, Map.merge(socket.assigns.names, Messages.sender_names(new)))
    end
  end

  defp peer_where(%{type: "repo", repo: repo}) when is_binary(repo), do: repo
  defp peer_where(%{type: type}), do: "#{type} workspace"

  defp chain_title(%{status: "paused", paused_reason: reason}),
    do: "Paused by #{reason}. Joseph decides whether it goes on."

  defp chain_title(%{status: "ended", ended_reason: reason}), do: "Ended: #{reason}"
  defp chain_title(_chain), do: nil

  defp who("user"), do: "you"
  defp who("session/" <> id), do: "session " <> String.slice(id, 0, 8)
  defp who(sender), do: sender

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written.
  defp request_fields(event),
    do: Map.new(JosephWeb.PermissionView.fields(), &{&1, get(event, &1)})

  # The log's details are plain text, so an instant in one is given in UTC
  # and says so. The line above the log has it in the browser's zone.
  defp utc(text) do
    case DateTime.from_iso8601(to_string(text)) do
      {:ok, at, _offset} -> Calendar.strftime(at, "%H:%M UTC on %-d %B %Y")
      _error -> text
    end
  end

  defp get(event, key) do
    case event.payload do
      %{^key => value} -> value
      payload -> Map.get(payload, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  # What archiving does with the session's files, as the settings and the
  # files stand now. A named workspace and the direct lane's checkout are
  # never removed, and files that are gone already cannot come back.
  defp archive_detail(session, workspace) do
    "#{files_on_archive(session, workspace)} The files it put out are kept."
  end

  defp files_on_archive(_session, %Workspace{type: "named"}),
    do: "Its named workspace stays as it is."

  defp files_on_archive(_session, %Workspace{lane: "direct"}),
    do: "The repository's checkout it worked in stays for the next task."

  defp files_on_archive(%Session{files_removed_at: %DateTime{}}, _workspace), do: files_gone()

  defp files_on_archive(_session, %Workspace{type: type, removed_at: %DateTime{}})
       when type in ~w(scratch repo),
       do: files_gone()

  defp files_on_archive(_session, %Workspace{type: type}) when type in ~w(scratch repo),
    do: files_kept("Its workspace", " if nothing else uses it")

  defp files_on_archive(session, _none) do
    if File.exists?(Workspaces.private_dir(session.id)),
      do: files_kept("The directory it started in", ""),
      else: "It has no directory of its own left to keep."
  end

  defp files_gone,
    do: "Its workspace has been removed already, and unarchiving will not bring it back."

  defp files_kept(what, unless_used) do
    case Joseph.Preferences.archive_days() do
      0 ->
        "#{what} is removed#{unless_used}."

      days ->
        "#{what} is kept for #{days} #{if days == 1, do: "day", else: "days"} and then " <>
          "removed#{unless_used}, or sooner if the disk runs short of space. " <>
          "Unarchive it before then to get it back as it was."
    end
  end
end
