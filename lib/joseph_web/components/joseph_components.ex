defmodule JosephWeb.JosephComponents do
  @moduledoc """
  Components shared by the dashboard and the session page.
  """

  use Phoenix.Component
  use Gettext, backend: JosephWeb.Gettext

  import JosephWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  A session's status as a small coloured label.

  A session that needs looking at (`attention`) says why in place of its
  status, in the colour of one that waits for input: a worker that stopped
  without a report, or a session whose turn has gone quiet.
  """
  attr :status, :string, required: true
  attr :attention, :string, default: nil
  attr :wait_for, :string, default: nil, doc: "the harness whose limit the task waits for"

  def status(assigns) do
    ~H"""
    <span
      data-attention={@attention}
      data-reset-wait={@wait_for}
      data-tone={attention_tone(@attention) || status_tone(@status)}
      data-live={@status in ~w(starting running) && !@attention}
      title={attention_title(@attention) || wait_title(@wait_for)}
      class="glass-chip"
    >
      <span class="dot" />
      {attention_label(@attention) || wait_label(@wait_for) || status_label(@status)}
    </span>
    """
  end

  # A task that waits for a usage limit to reset needs nobody, so it
  # keeps the colour of its status.
  defp wait_label(nil), do: nil
  defp wait_label(_harness), do: "waiting for a reset"

  defp wait_title(nil), do: nil

  defp wait_title(harness),
    do: "The task waits for the usage limit of #{harness} to reset. The server then starts it."

  @doc """
  The line that says a task waits for its harness's usage limit to reset
  and until about when (`Joseph.Tasks.Resets`), in the browser's time
  zone. Nothing for a task that does not wait.
  """
  attr :id, :string, required: true
  attr :session, :map, required: true
  attr :class, :any, default: "text-xs text-ink-muted"

  def reset_wait(assigns) do
    ~H"""
    <p :if={@session.wait_for} id={@id} class={["flex items-start gap-1.5", @class]}>
      <.icon name="hero-clock-mini" class="mt-px size-3.5 shrink-0" />
      <span class="min-w-0 break-words">
        {if @session.status == "queued", do: "Starts", else: "Carries on"} once the usage limit of {@session.wait_for} has reset<span :if={
          @session.wait_until
        }>, about <.clock id={"#{@id}-at"} at={@session.wait_until} /></span>
      </span>
    </p>
    """
  end

  @doc """
  The line that says what a task waits for that is not a person, and by
  when it looks again (`Joseph.Tasks.declare_wait/4`), in the browser's
  time zone. `wait` is from `Joseph.Sessions.waits/1`. Nothing for a task
  that does not wait.
  """
  attr :id, :string, required: true
  attr :wait, :map, required: true
  attr :class, :any, default: "text-xs text-ink-muted"

  def task_wait(assigns) do
    ~H"""
    <p :if={@wait} id={@id} class={["flex items-start gap-1.5", @class]}>
      <.icon name="hero-clock-mini" class="mt-px size-3.5 shrink-0" />
      <span class="min-w-0 break-words">
        Waits for {@wait.reason}, looks again by <.clock id={"#{@id}-until"} at={@wait.until} />
      </span>
    </p>
    """
  end

  @doc "A task's `attention` in a few words, or `nil` for none."
  def attention_label("stopped_without_report"), do: "stopped, no report"
  def attention_label("stalled"), do: "running, gone quiet"
  def attention_label("turn_failed"), do: "stopped on an error"
  def attention_label("blocked"), do: "waiting at a prompt"
  def attention_label("awaiting_peer"), do: "waiting for a peer"
  def attention_label("waiting"), do: "waiting"
  def attention_label("peer_no_reply"), do: "no reply from its peer"
  def attention_label("message_unconfirmed"), do: "did a message arrive?"
  def attention_label("message_waiting"), do: "cannot take a message"
  def attention_label(_attention), do: nil

  defp attention_title("stopped_without_report"),
    do:
      "The task's turn ended and it neither asked for input nor finished. It waits for a message."

  defp attention_title("stalled"),
    do: "The task is in a turn, but its terminal has shown nothing new for a long time."

  defp attention_title("turn_failed"),
    do: "The task's turn ended in an error and it reported nothing. It waits for a message."

  defp attention_title("blocked"),
    do:
      "The task's agent was waiting at a prompt in its terminal when the server last heard from it."

  defp attention_title("awaiting_peer"),
    do: "The task sent another task a question and waits for its reply."

  defp attention_title("waiting"),
    do:
      "The task waits for something that is not a person. It carries on by itself, and the " <>
        "server has it look again when its time is up."

  defp attention_title("peer_no_reply"),
    do:
      "The task waited for another task's reply, which did not come in time. It waits for a message."

  defp attention_title("message_unconfirmed"),
    do:
      "It isn't known whether a message arrived. Choose on this session's page whether to send it again."

  defp attention_title("message_waiting"),
    do: "A message, or the start, has been waiting for some time. The server keeps trying."

  defp attention_title(_attention), do: nil

  # A task that waits for its peer, or for something else that is not a
  # person, needs nobody, so it keeps the colour of its status.
  defp attention_tone(nil), do: nil
  defp attention_tone(waits) when waits in ["awaiting_peer", "waiting"], do: nil
  defp attention_tone(_attention), do: "warning"

  defp status_label("waiting_input"), do: "waiting for input"
  defp status_label(status), do: status

  # The tone of the chip (`glass-chip` in glass.css), or none for grey.
  defp status_tone(status) when status in ~w(starting running), do: "info"
  defp status_tone("waiting_input"), do: "warning"
  defp status_tone("completed"), do: "success"
  defp status_tone(status) when status in ~w(failed cancelled), do: "danger"
  defp status_tone(_status), do: nil

  @doc """
  Shows a picture from the conversation full screen, over the page.

  The `ImageViewer` hook opens it when a picture's link (`a.file-image`,
  from `JosephWeb.Markdown`) or a link to a picture (`a.file-view`) is
  clicked, and fills in the picture. The buttons at the sides step through
  the pictures and picture links of the same message; the hook shows them
  when the message has more than one. It is the browser's to keep, so a
  change from the server neither closes it nor empties it. The backdrop is
  dark in both themes. The padding keeps the buttons clear of a phone's
  notch and home indicator.
  """
  attr :id, :string, default: "image-viewer"

  def image_viewer(assigns) do
    ~H"""
    <div id={@id} phx-hook="ImageViewer" phx-update="ignore">
      <%!-- No class here may set display: a dialog that is not open is hidden
      by the browser's own rule, which such a class would override. --%>
      <dialog
        id={"#{@id}-dialog"}
        role="dialog"
        aria-modal="true"
        aria-label="Image"
        class="image-viewer fixed inset-0 m-0 size-full max-h-none max-w-none overflow-hidden overscroll-contain border-0 bg-[#11111b]/95 p-0 text-[#cdd6f4] backdrop:bg-[#11111b]"
      >
        <div
          data-image-viewer-stage
          class="absolute inset-0 grid place-items-center pb-[max(1rem,env(safe-area-inset-bottom))] pl-[max(0.5rem,env(safe-area-inset-left))] pr-[max(0.5rem,env(safe-area-inset-right))] pt-[calc(3.5rem+env(safe-area-inset-top))]"
        >
          <img
            id={"#{@id}-image"}
            alt=""
            class="max-h-full max-w-full min-h-0 min-w-0 rounded-sm object-contain"
          />
        </div>
        <button
          type="button"
          id={"#{@id}-previous"}
          data-image-viewer-step="-1"
          hidden
          aria-label="Previous image"
          title="Previous"
          class="absolute left-[max(0.5rem,env(safe-area-inset-left))] top-1/2 grid size-11 -translate-y-1/2 cursor-pointer place-items-center rounded-full bg-[#11111b]/70 text-white ring-1 ring-white/20 transition hover:bg-[#313244] active:scale-95 disabled:cursor-default disabled:opacity-30 disabled:hover:bg-[#11111b]/70 disabled:active:scale-100 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[#b4a6fa]"
        >
          <.icon name="hero-chevron-left" class="size-6" />
        </button>
        <button
          type="button"
          id={"#{@id}-next"}
          data-image-viewer-step="1"
          hidden
          aria-label="Next image"
          title="Next"
          class="absolute right-[max(0.5rem,env(safe-area-inset-right))] top-1/2 grid size-11 -translate-y-1/2 cursor-pointer place-items-center rounded-full bg-[#11111b]/70 text-white ring-1 ring-white/20 transition hover:bg-[#313244] active:scale-95 disabled:cursor-default disabled:opacity-30 disabled:hover:bg-[#11111b]/70 disabled:active:scale-100 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[#b4a6fa]"
        >
          <.icon name="hero-chevron-right" class="size-6" />
        </button>
        <div class="absolute inset-x-0 top-0 flex items-center gap-2 pb-2 pl-[max(0.75rem,env(safe-area-inset-left))] pr-[max(0.5rem,env(safe-area-inset-right))] pt-[max(0.5rem,env(safe-area-inset-top))]">
          <a
            id={"#{@id}-original"}
            target="_blank"
            rel="noopener"
            class="inline-flex h-10 items-center gap-1.5 rounded-md px-2 text-sm text-[#cdd6f4]/80 underline-offset-4 transition hover:text-white hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[#b4a6fa]"
          >
            Open original <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
          </a>
          <span
            id={"#{@id}-count"}
            data-image-viewer-count
            hidden
            aria-live="polite"
            class="ml-auto px-2 text-sm tabular-nums text-[#cdd6f4]/70"
          ></span>
          <button
            type="button"
            id={"#{@id}-close"}
            data-image-viewer-close
            autofocus
            aria-label="Close the image"
            title="Close"
            class="ml-auto grid size-11 cursor-pointer place-items-center rounded-full bg-white/10 text-white transition hover:bg-white/20 active:scale-95 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-[#b4a6fa]"
          >
            <.icon name="hero-x-mark" class="size-6" />
          </button>
        </div>
      </dialog>
    </div>
    """
  end

  @doc """
  Shows a Markdown document from a task's files area over the page, in the
  app's own light or dark theme.

  The `MarkdownViewer` hook opens it when a link to a document
  (`a.file-markdown`, from `JosephWeb.Markdown` and the session page's
  list of files) is clicked, fetches the document rendered from
  `/documents/<session id>/<path>` (`JosephWeb.DocumentController`) and
  puts it in the article. A link in the document to another document opens
  that one in its place. The title is the document's first heading, or its
  file name. The bar holds the file as it is (in a new tab), a download
  and the close button. It is the browser's to keep, so a change from the
  server neither closes it nor empties it. On a phone it fills the screen,
  clear of the notch and the home indicator; from the `sm` width it is a
  sheet over a dimmed page.
  """
  attr :id, :string, default: "markdown-viewer"

  def markdown_viewer(assigns) do
    ~H"""
    <div id={@id} phx-hook="MarkdownViewer" phx-update="ignore">
      <%!-- As with the image viewer, no class here may set display. --%>
      <dialog
        id={"#{@id}-dialog"}
        aria-modal="true"
        aria-labelledby={"#{@id}-title"}
        class="markdown-viewer fixed inset-0 m-0 size-full max-h-none max-w-none overflow-hidden overscroll-contain border-0 bg-base-100 p-0 text-ink sm:m-auto sm:h-[calc(100dvh-3rem)] sm:w-[min(56rem,calc(100vw-3rem))] sm:rounded-[22px] sm:shadow-2xl sm:ring-1 sm:ring-rim"
      >
        <div class="flex size-full flex-col">
          <div class="flex shrink-0 items-center gap-1.5 border-b border-rim pb-2 pl-[max(1rem,env(safe-area-inset-left))] pr-[max(0.5rem,env(safe-area-inset-right))] pt-[max(0.5rem,env(safe-area-inset-top))] sm:pl-5 sm:pr-2 sm:pt-2">
            <.icon name="hero-document-text" class="size-5 shrink-0 text-ink-muted" />
            <div class="min-w-0 flex-1 py-1">
              <h2
                id={"#{@id}-title"}
                data-markdown-viewer-title
                class="truncate text-sm font-semibold leading-5"
              >
                Document
              </h2>
              <p
                id={"#{@id}-name"}
                data-markdown-viewer-name
                hidden
                class="truncate text-xs leading-4 text-ink-muted"
              >
              </p>
            </div>
            <a
              id={"#{@id}-raw"}
              data-markdown-viewer-raw
              target="_blank"
              rel="noopener"
              title="Open the file as it is, in a new tab"
              class="glass-btn glass-btn-quiet min-h-11 px-3 max-sm:w-11 max-sm:px-0"
            >
              <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
              <span class="max-sm:sr-only">Raw</span>
              <span class="sr-only">file, in a new tab</span>
            </a>
            <a
              id={"#{@id}-download"}
              data-markdown-viewer-download
              download
              title="Download the file"
              class="glass-btn glass-btn-quiet glass-btn-icon min-h-11 w-11"
            >
              <.icon name="hero-arrow-down-tray-mini" class="size-4" />
              <span class="sr-only">Download</span>
            </a>
            <button
              type="button"
              id={"#{@id}-close"}
              data-markdown-viewer-close
              aria-label="Close the document"
              title="Close"
              class="glass-btn glass-btn-quiet glass-btn-icon min-h-11 w-11"
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>
          <div
            id={"#{@id}-scroll"}
            data-markdown-viewer-scroll
            tabindex="0"
            role="region"
            aria-labelledby={"#{@id}-title"}
            class="min-h-0 flex-1 overflow-y-auto overscroll-contain outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-[var(--glass-accent)]"
          >
            <div class="mx-auto max-w-[46rem] px-[max(1.25rem,env(safe-area-inset-left))] pb-[max(2.5rem,env(safe-area-inset-bottom))] pt-6 sm:px-10 sm:pt-8">
              <p
                id={"#{@id}-status"}
                data-markdown-viewer-status
                role="status"
                class="text-sm text-ink-muted empty:hidden"
              >
              </p>
              <article
                id={"#{@id}-body"}
                data-markdown-viewer-body
                class="markdown markdown-document"
              >
              </article>
            </div>
          </div>
        </div>
      </dialog>
    </div>
    """
  end

  @doc """
  The app's own confirmation dialog, which asks in place of the browser's
  `confirm()` box. The root layout renders it once, outside LiveView, and
  `assets/js/confirm_dialog.js` opens it for any element with
  `data-confirm` and fills it in from that element's attributes
  (`data-confirm-detail`, `data-confirm-action`, `data-confirm-dismiss`,
  `data-confirm-tone`). It is a native modal dialog, `role="alertdialog"`,
  of the thickest glass: centred on a wide screen and a sheet from the
  bottom on a phone (`.confirm-dialog` in app.css). Its words here are
  only placeholders.
  """
  attr :id, :string, default: "confirm-dialog"

  def confirm_dialog(assigns) do
    ~H"""
    <%!-- As with the viewers, no class here may set display: a dialog that
    is not open is hidden by the browser's own rule. --%>
    <dialog
      id={@id}
      role="alertdialog"
      aria-modal="true"
      aria-labelledby={"#{@id}-title"}
      data-tone="default"
      class="confirm-dialog glass glass-sheet"
    >
      <div class="confirm-dialog-grip" aria-hidden="true"></div>
      <div class="flex items-start gap-3.5">
        <span class="confirm-dialog-icon" aria-hidden="true">
          <.icon name="hero-exclamation-triangle" class="confirm-dialog-icon-danger size-5" />
          <.icon name="hero-question-mark-circle" class="confirm-dialog-icon-default size-5" />
        </span>
        <div class="min-w-0 flex-1 pt-1.5">
          <h2
            id={"#{@id}-title"}
            data-confirm-dialog-title
            class="text-base font-semibold leading-6 tracking-tight [overflow-wrap:anywhere]"
          >
            Are you sure?
          </h2>
          <p
            id={"#{@id}-detail"}
            data-confirm-dialog-detail
            hidden
            class="mt-1.5 text-sm leading-5 text-ink-muted [overflow-wrap:anywhere]"
          >
          </p>
        </div>
      </div>
      <div class="confirm-dialog-actions">
        <button type="button" id={"#{@id}-cancel"} data-confirm-dialog-cancel class="glass-btn">
          Cancel
        </button>
        <button
          type="button"
          id={"#{@id}-confirm"}
          data-confirm-dialog-confirm
          class="glass-btn glass-btn-primary"
        >
          OK
        </button>
      </div>
    </dialog>
    """
  end

  @doc """
  A button of glass (`glass-btn` in glass.css). `variant` is `primary`,
  `danger` or `quiet`.
  """
  attr :variant, :string, default: "quiet"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled type name value form)
  slot :inner_block, required: true

  def action(assigns) do
    ~H"""
    <button
      class={[
        "glass-btn disabled:pointer-events-none",
        @variant == "primary" && "glass-btn-primary",
        @variant == "danger" && "glass-btn-danger",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  @doc """
  The thin bar of the message box, which fills from the left: how far a
  file has been uploaded, and how much of the time before the assistant
  gesture's words are sent has gone. Both are drawn here, so that they stay
  alike. It is as wide as the room it stands in: the line of a flex row that
  is left over, or the whole width of a block.

  With a `label` it is a progress bar to a screen reader. Without one it is
  hidden from it, for a place that says the same in words.
  """
  attr :value, :integer, default: 0, doc: "how full it is, from 0 to 100"
  attr :label, :string, default: nil
  attr :rest, :global

  def progress_bar(assigns) do
    ~H"""
    <span
      role={@label && "progressbar"}
      aria-label={@label}
      aria-valuemin={@label && "0"}
      aria-valuemax={@label && "100"}
      aria-valuenow={@label && @value}
      aria-hidden={!@label && "true"}
      class="block h-1 min-w-14 flex-1 overflow-hidden rounded-full bg-(--glass-line)"
      {@rest}
    >
      <span
        class="block h-full rounded-full bg-primary transition-[width] duration-200 motion-reduce:transition-none"
        style={"width: #{@value}%"}
      ></span>
    </span>
    """
  end

  @doc """
  A request from an agent to do something, with buttons to allow or refuse
  it. `event` is the `permission_requested` event, and `views` what
  `JosephWeb.PermissionComponents.views/2` gives, so that drawing the card
  again does not work the request out again.

  The card is a `<dialog>` that the style sheet shows in the page while it
  is closed (`.permission-card` in `app.css`). Opened as a modal dialog by
  the `PermissionCard` hook, the same element fills the screen. So the two
  views cannot differ, there is one pair of answer buttons, and a change
  from the server reaches both. The request scrolls between the heading
  and the buttons, which stay in reach.
  """
  attr :event, :map, required: true
  attr :views, :map, required: true
  attr :session_name, :string, default: nil
  attr :topics, :list, default: [], doc: "the task's topics, each with `name` and `colour`"

  def permission(assigns) do
    %{session_id: session, seq: seq} = assigns.event
    {_payload, view} = Map.fetch!(assigns.views, {session, seq})

    assigns =
      assigns
      |> assign(:key, "#{session}-#{seq}")
      |> assign(:colour, Joseph.Topics.colour(assigns.topics))
      |> assign(:view, view)

    ~H"""
    <div id={"permission-#{@key}-slot"} class="permission-slot">
      <dialog
        id={"permission-#{@key}"}
        phx-hook="PermissionCard"
        aria-labelledby={"permission-#{@key}-title"}
        data-colour={@colour}
        title={topic_title(@topics)}
        style={topic_bar_style(@colour)}
        class={[
          "permission-card glass glass-card glass-warm",
          @colour && "topic-bar"
        ]}
      >
        <div class="permission-head flex shrink-0 items-start gap-2">
          <.icon name="hero-shield-exclamation" class="my-2 size-4 shrink-0 text-warning" />
          <div
            id={"permission-#{@key}-title"}
            class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 py-1.5 text-sm font-semibold"
          >
            <span :if={@session_name} class="min-w-0 break-words">{@session_name}</span>
            <span class="font-normal text-ink-muted">
              {if @view.title?, do: "needs a decision:", else: "wants to use"}
            </span>
            <code
              id={"permission-#{@key}-tool"}
              class="exact-inline min-w-0 rounded-md bg-well px-1.5 py-0.5 text-xs"
            ><JosephWeb.PermissionComponents.pieces line={@view.tool} /></code>
            <span
              :if={@view.via}
              id={"permission-#{@key}-via"}
              class="min-w-0 break-words text-xs font-normal text-ink-muted"
            >
              from
              <span class="exact-inline"><JosephWeb.PermissionComponents.pieces line={@view.via} /></span>
            </span>
          </div>
          <button
            type="button"
            id={"permission-#{@key}-expand"}
            data-permission-expand
            aria-haspopup="dialog"
            aria-label="Show this request full screen"
            title="Full screen"
            class="glass-btn glass-btn-quiet glass-btn-icon -mr-1 shrink-0"
          >
            <.icon name="hero-arrows-pointing-out" class="size-5" />
          </button>
          <button
            type="button"
            id={"permission-#{@key}-collapse"}
            data-permission-collapse
            aria-label="Close full screen without answering"
            title="Close full screen (Esc)"
            class="glass-btn glass-btn-quiet glass-btn-icon min-h-11 w-11 shrink-0"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>
        <JosephWeb.PermissionComponents.notice
          id={"permission-#{@key}"}
          view={@view}
          class="permission-notice shrink-0"
        />
        <div
          id={"permission-#{@key}-scroll"}
          data-permission-scroll
          tabindex="0"
          role="region"
          aria-label="What it asks for"
          class="permission-scroll outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-[var(--glass-accent)]"
        >
          <JosephWeb.PermissionComponents.input id={"permission-#{@key}"} view={@view} />
        </div>
        <p
          id={"permission-#{@key}-more"}
          data-permission-more
          phx-update="ignore"
          aria-hidden="true"
          class="permission-more shrink-0 text-xs text-ink-muted"
          hidden
        >
        </p>
        <div class="permission-foot flex shrink-0 gap-2">
          <.action
            id={"allow-#{@key}"}
            variant="primary"
            data-permission-answer
            phx-click="allow"
            phx-value-session={@event.session_id}
            phx-value-request={@event.seq}
          >
            <.icon name="hero-check" class="size-4" /> Allow
          </.action>
          <.action
            id={"deny-#{@key}"}
            variant="danger"
            data-permission-answer
            phx-click="deny"
            phx-value-session={@event.session_id}
            phx-value-request={@event.seq}
          >
            <.icon name="hero-x-mark" class="size-4" /> Deny
          </.action>
        </div>
      </dialog>
    </div>
    """
  end

  @doc """
  What a session is called on the page: its name, or its kind when it has
  none. A session of kind `coordinator` is Joseph's own.
  """
  def session_title(%{kind: "coordinator"}), do: "Joseph"
  def session_title(%{name: name, kind: kind}), do: name || kind

  @doc """
  Text with the web addresses in it made into links that open in a new
  tab. Everything else is escaped, so the text may come from an agent.
  """
  def linkify(text) do
    parts =
      ~r{https?://[^\s<>"'`]+[^\s<>"'`.,;:!?)\]]}
      |> Regex.split(to_string(text), include_captures: true)
      |> Enum.map(fn part ->
        escaped = part |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

        if String.starts_with?(part, ["http://", "https://"]) do
          [
            ~s(<a class="underline underline-offset-2 hover:text-primary" href="),
            escaped,
            ~s(" target="_blank" rel="noopener noreferrer">),
            escaped,
            "</a>"
          ]
        else
          escaped
        end
      end)

    {:safe, parts}
  end

  @doc """
  A link that opens a workspace in the editor (`Joseph.Editor`), in a new
  tab. `href` is a link from `Joseph.Editor.link/1` or `link_for/1`, and
  nothing is drawn without one, as when the server has no editor.

  Both forms use the same pencil icon. With `icon_only`, the link is a
  small round button with the pencil alone, for a list of many: its words go to screen readers, with `name` in them when one
  is given ("Open pricing-page in VS Code"), and to the tooltip.
  """
  attr :href, :string, default: nil
  attr :id, :string, required: true
  attr :class, :any, default: nil
  attr :icon_only, :boolean, default: false
  attr :name, :string, default: nil, doc: "with icon_only, what the link opens"

  def code_link(%{icon_only: true} = assigns) do
    ~H"""
    <a
      :if={@href}
      id={@id}
      href={@href}
      target="_blank"
      rel="noopener"
      title="Open in VS Code"
      class={["glass-btn glass-btn-quiet glass-btn-icon code-link-icon", @class]}
    >
      <.icon name={code_icon()} class="size-4" />
      <span class="sr-only">{if(@name, do: "Open #{@name} in VS Code", else: "Open in VS Code")}</span>
    </a>
    """
  end

  def code_link(assigns) do
    ~H"""
    <a
      :if={@href}
      id={@id}
      href={@href}
      target="_blank"
      rel="noopener"
      class={
        [
          "inline-flex min-w-0 items-center gap-1.5 text-xs font-semibold text-primary transition hover:underline hover:underline-offset-2",
          # Tall enough for a finger where there is no mouse.
          "[@media(pointer:coarse)]:min-h-9",
          @class
        ]
      }
    >
      <.icon name={code_icon()} class="size-3.5 shrink-0" />
      <span>Open in VS Code</span>
    </a>
    """
  end

  # The one icon for "Open in VS Code", in both forms of the link. It is
  # written out in full so that Tailwind finds it.
  defp code_icon, do: "hero-pencil-square-mini"

  @doc """
  A button that opens a workspace in a terminal of the user's own: it
  copies `command`, from `Joseph.Workspaces.SshCommand.command/1`, for the
  user to paste, and says so in a toast (`assets/js/copy_command.js`).
  Nothing is drawn without a command.

  It looks like `code_link/1` with `icon_only`, beside which it goes: a
  small round button with a terminal prompt, titled "Open in terminal",
  whose words for screen readers name the workspace when `name` is given.
  """
  attr :command, :string, default: nil
  attr :id, :string, required: true
  attr :name, :string, default: nil, doc: "what the command opens"

  def terminal_button(assigns) do
    ~H"""
    <button
      :if={@command}
      type="button"
      id={@id}
      data-copy-command={@command}
      data-copied="SSH command copied. Paste it into your terminal."
      title="Open in terminal"
      class="glass-btn glass-btn-quiet glass-btn-icon code-link-icon"
    >
      <.icon name="hero-command-line-mini" class="size-4" />
      <span class="sr-only">{if(@name, do: "Open #{@name} in terminal", else: "Open in terminal")}</span>
    </button>
    """
  end

  @doc """
  A project's icon (`Joseph.Workspaces.Icons`) where it has one, or the
  generic icon `fallback` where it has none (`src` is `nil`). The picture
  says nothing the words beside it do not, so it has no text of its own.
  It keeps its shape inside the square `class` gives it, on a faint tile
  that keeps a dark icon visible on the dark theme
  (`.workspace-icon` in `app.css`).
  """
  attr :src, :string, default: nil
  attr :fallback, :string, required: true, doc: "a full `hero-*` name"
  attr :id, :string, default: nil
  attr :class, :string, default: "size-4"

  def workspace_icon(%{src: src} = assigns) when is_binary(src) do
    ~H"""
    <img
      id={@id}
      src={@src}
      alt=""
      decoding="async"
      draggable="false"
      data-workspace-icon
      class={["workspace-icon shrink-0", @class]}
    />
    """
  end

  def workspace_icon(assigns) do
    ~H"""
    <span id={@id} class={[@fallback, "shrink-0", @class]} aria-hidden="true" />
    """
  end

  @doc """
  Whether a task runs inside the sandbox (`Joseph.Sandbox`) or outside it,
  with the rule of the policy that decided, which is why. Nothing is
  drawn for a session with no rule: one started on a server that has no
  sandbox, or before it had one, and Joseph's own.

  A task that must be sandboxed is said to be in the sandbox only once
  its agent has started there, which is when the session has the
  harness's ID for it: the server records that with a start the sandbox
  confirmed from inside (`Joseph.Harness.Tmux.start/3`). Until then, and
  for a task whose start failed, the mark says that the sandbox is
  required.
  """
  attr :session, :map, required: true
  attr :id, :string, required: true
  attr :rule, :boolean, default: false, doc: "whether the rule is written out, not only a title"
  attr :class, :any, default: nil

  def sandbox_mark(assigns) do
    assigns = assign(assigns, :state, sandbox_state(assigns.session))

    ~H"""
    <p
      :if={@session.sandbox_rule}
      id={@id}
      data-sandbox={@state}
      title={"The policy decided: #{@session.sandbox_rule}"}
      class={["flex items-center gap-1.5 text-xs text-ink-muted", @class]}
    >
      <.icon
        name={
          if @state == "inside", do: "hero-shield-check-mini", else: "hero-shield-exclamation-mini"
        }
        class={
          if @state == "outside", do: "size-3.5 shrink-0 text-warning", else: "size-3.5 shrink-0"
        }
      />
      <span class="min-w-0 break-words">
        {sandbox_label(@state)}
        <span :if={@rule}>({@session.sandbox_rule})</span>
        <span :if={!@rule} class="sr-only">({@session.sandbox_rule})</span>
      </span>
    </p>
    """
  end

  defp sandbox_state(%{sandbox: true, native_session_id: id}) when is_binary(id), do: "inside"
  defp sandbox_state(%{sandbox: true}), do: "required"
  defp sandbox_state(_session), do: "outside"

  defp sandbox_label("inside"), do: "In the sandbox"
  defp sandbox_label("required"), do: "Sandbox required"
  defp sandbox_label("outside"), do: "Outside the sandbox"

  @doc """
  A link to a task's pull request, which opens in a new tab. Only an
  `http` or `https` address is made into a link.
  """
  attr :url, :string, required: true
  attr :id, :string, required: true
  attr :class, :any, default: nil

  def pr_link(assigns) do
    ~H"""
    <a
      :if={Joseph.Workspaces.web_address(@url)}
      id={@id}
      href={@url}
      target="_blank"
      rel="noopener noreferrer"
      title={@url}
      class={[
        "inline-flex min-w-0 items-center gap-1.5 text-xs font-semibold text-primary transition hover:underline hover:underline-offset-2",
        @class
      ]}
    >
      <.icon name="hero-arrow-top-right-on-square-mini" class="size-3.5 shrink-0" />
      <span class="truncate">{pr_label(@url)}</span>
    </a>
    """
  end

  @doc """
  A pull request's address in a few words: `Pull request #12` when the
  address ends in a number, as GitHub's and most others do, and
  `Pull request` otherwise.
  """
  def pr_label(url) do
    case Regex.run(~r{/(?:pull|pulls|merge_requests|pull-requests)/(\d+)/?(?:[?#].*)?$}, url) do
      [_, number] -> "Pull request ##{number}"
      nil -> "Pull request"
    end
  end

  @doc """
  The style that gives an element with the `topic-bar` class its edge in
  topic colour number `colour` (`Joseph.Topics.colour/1`). With none
  (`nil`) there is no style, and the edge is the neutral grey.
  """
  def topic_bar_style(colour) when is_integer(colour), do: "--topic-bar: #{topic_colour(colour)}"
  def topic_bar_style(_colour), do: nil

  @doc "The CSS colour of topic colour number `colour`, or the neutral one for `nil`."
  def topic_colour(colour) when is_integer(colour), do: "var(--topic-#{colour})"
  def topic_colour(_colour), do: "var(--topic-none)"

  @doc """
  What says in words which topics an element's colour stands for, as a
  `title`: `Topic: Fitness`. Takes names or maps with `name`, and gives
  `nil` when there are none.
  """
  def topic_title(nil), do: nil
  def topic_title([]), do: nil
  def topic_title([%{name: _} | _] = topics), do: topic_title(Enum.map(topics, & &1.name))
  def topic_title([name]), do: "Topic: #{name}"
  def topic_title(names) when is_list(names), do: "Topics: #{Enum.join(names, ", ")}"

  @doc "A topic's name beside a dot in its colour."
  attr :topic, :map, required: true, doc: "a map with `name` and `colour`"
  attr :id, :string, default: nil

  def topic_tag(assigns) do
    ~H"""
    <span
      id={@id}
      data-topic={@topic.name}
      data-colour={@topic.colour}
      class="inline-flex min-w-0 items-center gap-1"
    >
      <span class="topic-dot" style={topic_bar_style(@topic.colour)} />
      <span class="truncate">{@topic.name}</span>
    </span>
    """
  end

  @doc "A workspace in a few words: the repository and branch, or the kind of area."
  def workspace_label(nil), do: nil

  def workspace_label(%{type: "repo", lane: "direct", repo: repo, branch: branch}),
    do: "#{repo} · #{branch || "default branch"} (direct)"

  def workspace_label(%{type: "repo", repo: repo, branch: branch}), do: "#{repo} · #{branch}"
  def workspace_label(%{type: "named", vault_path: "workspaces/" <> name}), do: name
  def workspace_label(%{type: type}), do: type

  @doc """
  A session's harness, model and effort in a few words, or `nil` for a
  session with no harness. The model and effort are the ones it was
  launched with. When the harness was left to choose, the label says
  `default`, with what the harness has reported it is using if it has. A
  reported value that differs from what was asked for is shown beside it.
  """
  def settings_label(%{harness: nil}), do: nil

  def settings_label(%{harness: harness} = session) do
    Enum.join(
      [
        harness,
        setting_label("model", session.model, session.model_in_use),
        setting_label("effort", session.effort, session.effort_in_use)
      ],
      " · "
    )
  end

  defp setting_label(what, nil, nil), do: "default #{what}"
  defp setting_label(what, nil, in_use), do: "#{what} #{in_use} (default)"
  defp setting_label(what, asked, in_use) when in_use in [nil, asked], do: "#{what} #{asked}"
  defp setting_label(what, asked, in_use), do: "#{what} #{asked} (#{in_use} in use)"

  @doc """
  A session's harness, model and effort in as few words as the task card
  has room for, such as `claude-code · opus 5.5 · medium`, or `nil` for a
  session with no harness. The model and effort are each what the harness
  reported if it has, and otherwise what the session was launched with. A
  part left to the harness that it has not reported yet is left out, so the
  label can be the harness alone. `settings_label/1` has the full story.
  """
  def short_settings_label(%{harness: nil}), do: nil

  def short_settings_label(%{harness: harness} = session) do
    model = known(session.model_in_use) || known(session.model)
    effort = known(session.effort_in_use) || known(session.effort)

    [harness, model && short_model(model), effort]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @doc """
  The model alone, such as `opus 5.5`, for the conversation toolbar. A model the harness has not reported
  yet falls back to the harness's name, and a session with no harness gives
  `nil`.
  """
  def model_label(%{harness: nil}), do: nil

  def model_label(%{harness: harness} = session) do
    model = known(session.model_in_use) || known(session.model)
    (model && short_model(model)) || harness
  end

  @doc """
  The effort a session runs with, as `short_settings_label/1` words it, or
  `nil` when none is known. The conversation toolbar shows it from `sm` up.
  """
  def effort_label(%{harness: nil}), do: nil
  def effort_label(session), do: known(session.effort_in_use) || known(session.effort)

  defp known(value) when value in [nil, "", "default"], do: nil
  defp known(value), do: value

  @doc """
  A model's family and version from its id: `claude-opus-5-5` and
  `claude-opus-5-5-20261101` are both `opus 5.5`. A date or other suffix is
  dropped. Anything else, such as the alias `opus` or a name of a shape
  not known here, comes back as it is, and `nil` or `default` as `nil`.
  """
  def short_model(model) do
    case known(model) &&
           Regex.run(~r/^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:[-@\[].*)?$/, model) do
      [_, family, major | minor] -> "#{family} #{Enum.join([major | minor], ".")}"
      _ -> known(model)
    end
  end

  @doc """
  The button that takes a scrolled list back to its end. Put it straight
  after the list and name it in the list's `data-jump`. The `ScrollBottom`
  hook shows it while the reader is scrolled back, and counts on it what
  has arrived since. The hook owns the button, so patches leave it alone.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true

  def jump_to_end(assigns) do
    ~H"""
    <div id={@id} phx-update="ignore" data-underlay-lift class="relative z-10 h-0">
      <button
        type="button"
        id={"#{@id}-button"}
        inert
        aria-label={@label}
        title={@label}
        data-label={@label}
        class={[
          "glass glass-thick absolute bottom-3 left-1/2 flex size-10 -translate-x-1/2 items-center justify-center",
          "cursor-pointer rounded-full text-ink",
          "transition duration-200 hover:bg-fill-hover active:scale-95 motion-reduce:transition-none",
          "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary",
          "inert:pointer-events-none inert:translate-y-2 inert:opacity-0"
        ]}
      >
        <.icon name="hero-arrow-down-mini" class="size-5" />
        <span
          data-count
          hidden
          aria-hidden="true"
          class="absolute -right-1.5 -top-1.5 min-w-5 rounded-full bg-primary px-1.5 text-center text-[11px] font-semibold leading-5 tabular-nums text-primary-content"
        ></span>
      </button>
    </div>
    """
  end

  @doc """
  The latest progress note of a task: the `progress` event a worker wrote
  with `report_progress`. A note marked as important has a flag and a
  stronger colour. With `clamp` the note is cut to two lines, for a card.
  A long word or address breaks, so the note never grows wider than what
  holds it.
  """
  attr :id, :string, required: true
  attr :note, :map, required: true
  attr :clamp, :boolean, default: false
  attr :class, :any, default: nil

  def progress_note(assigns) do
    assigns = assign(assigns, :important?, assigns.note.payload["important"] == true)

    ~H"""
    <p
      id={@id}
      data-important={@important? && "true"}
      class={["flex items-start gap-1.5 text-xs text-ink-muted", @class]}
    >
      <.icon
        name={if(@important?, do: "hero-flag-mini", else: "hero-chat-bubble-left-ellipsis-mini")}
        class={
          if(@important?,
            do: "mt-px size-3.5 shrink-0 text-warning",
            else: "mt-px size-3.5 shrink-0"
          )
        }
      />
      <span class="sr-only">{if(@important?, do: "Important note:", else: "Latest note:")}</span>
      <span
        phx-no-format
        class={[
          "min-w-0 flex-1 break-words [overflow-wrap:anywhere]",
          @clamp && "line-clamp-2",
          !@clamp && "whitespace-pre-wrap",
          @important? && "text-ink"
        ]}
      >{@note.payload["message"]}</span>
      <.clock id={"#{@id}-at"} at={@note.inserted_at} class="shrink-0" />
    </p>
    """
  end

  @doc """
  A muted line for a task in a turn that has gone a while with no progress
  note: "No progress note for 25 min". `since` is when the task was last
  heard of, its latest note or the start of its turn, and `show_after` how long
  in milliseconds before the line shows. The `NoteAge` hook shows it and
  keeps the count going in the browser, so nothing is pushed as it ticks.
  """
  attr :id, :string, required: true
  attr :since, DateTime, required: true
  attr :show_after, :integer, required: true
  attr :class, :any, default: nil

  def no_note_line(assigns) do
    assigns =
      assign(assigns, :age, DateTime.diff(DateTime.utc_now(), assigns.since, :millisecond))

    ~H"""
    <p
      id={@id}
      phx-hook="NoteAge"
      phx-update="ignore"
      data-since={DateTime.to_iso8601(@since)}
      data-after={@show_after}
      hidden={@age < @show_after}
      class={["flex items-center gap-1.5 text-xs text-ink-faint", @class]}
    >
      <.icon name="hero-clock-mini" class="size-3.5 shrink-0" />
      <span data-role="age">{no_note_text(@age)}</span>
    </p>
    """
  end

  @doc "The words of `no_note_line/1` for an age in milliseconds. `NoteAge` says the same."
  def no_note_text(age_ms) do
    minutes = max(div(age_ms, 60_000), 0)

    span =
      if minutes < 60,
        do: "#{minutes} min",
        else: "#{div(minutes, 60)} h #{rem(minutes, 60)} min"

    "No progress note for #{span}"
  end

  @doc """
  When a task in a turn was last heard of, for `no_note_line/1`: its
  latest progress note or the start of its turn, whichever is later. `nil`
  for a task that is not in a turn.
  """
  def quiet_since(%{status: "running"}, note, turn_began) do
    [note && note.inserted_at, turn_began]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  def quiet_since(_session, _note, _turn_began), do: nil

  @doc """
  How long a task in a turn may go without a note before `no_note_line/1`
  shows: `config :joseph, :progress_reminder_after`, the same wait as
  before the worker is reminded. `nil` when that is off.
  """
  def no_note_after,
    do: Application.get_env(:joseph, :progress_reminder_after, :timer.minutes(15))

  @doc """
  Why an archive, unarchive or cancel did not work, in words for the
  user. `action` is `"archive"`, `"unarchive"` or `"cancel"`.
  """
  def archive_failure(action, {:invalid_transition, status, _to}) do
    case action do
      "unarchive" -> "That task is not archived, so there is nothing to unarchive."
      "archive" -> "A task that is #{status_words(status)} cannot be archived. Cancel it first."
      _ -> "A task that is #{status_words(status)} cannot be #{past(action)}."
    end
  end

  def archive_failure(_action, :not_found), do: "That task no longer exists."

  def archive_failure(_action, :unavailable),
    do: "The task did not answer in time. Try again in a moment."

  def archive_failure(_action, {:harness_not_stopped, _reason}),
    do: "The task's agent could not be stopped, so the task is still open. Try again in a moment."

  def archive_failure(action, _reason),
    do: "The task could not be #{past(action)}. Try again in a moment."

  defp past("archive"), do: "archived"
  defp past("unarchive"), do: "unarchived"
  defp past("cancel"), do: "cancelled"
  defp past(action), do: action

  defp status_words("waiting_input"), do: "waiting for input"
  defp status_words(status), do: String.replace(status, "_", " ")

  @doc """
  Whether a session's latest progress note is still news: it is while the
  session is open. A closed one has its report, which says more.
  """
  def progress_note?(%{status: status}, note),
    do: note != nil and status in ~w(starting running waiting_input idle)

  @doc """
  A time. It is rendered in UTC and the browser rewrites it in the
  reader's time zone.
  """
  attr :id, :string, required: true
  attr :at, :any, required: true
  attr :class, :any, default: nil
  attr :full, :boolean, default: false, doc: "the date and the time to the second"

  def clock(assigns) do
    ~H"""
    <time
      id={@id}
      phx-hook="LocalTime"
      datetime={DateTime.to_iso8601(@at)}
      data-full={@full}
      class={["tabular-nums", @class]}
    >
      {Calendar.strftime(@at, if(@full, do: "%-d %b %Y %H:%M:%S", else: "%H:%M"))} UTC
    </time>
    """
  end

  @doc """
  How long something has run, from the instant `from` to the instant `to`.
  Without `to` it is still running: the server writes the time so far and
  the `Elapsed` hook counts on from `data-from` in the browser, so nothing
  is sent for a tick. With `to` the text is the total and stays as it is.
  """
  attr :id, :string, required: true
  attr :from, :any, required: true
  attr :to, :any, default: nil
  attr :class, :any, default: nil

  def elapsed(assigns) do
    seconds = max(DateTime.diff(assigns.to || DateTime.utc_now(), assigns.from), 0)
    assigns = assign(assigns, :seconds, seconds)

    ~H"""
    <time
      id={@id}
      phx-hook="Elapsed"
      datetime={"PT#{@seconds}S"}
      data-from={DateTime.to_iso8601(@from)}
      data-to={@to && DateTime.to_iso8601(@to)}
      class={["tabular-nums", @class]}
    >
      {duration_label(@seconds)}
    </time>
    """
  end

  @doc """
  A number of seconds in words: seconds in the first minute, then
  "12 min", "1 h 05 min" and "2 d 3 h". The `Elapsed` hook writes the same.
  """
  def duration_label(seconds) when seconds < 60, do: "#{max(seconds, 0)} s"
  def duration_label(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"

  def duration_label(seconds) when seconds < 86_400 do
    minutes = seconds |> rem(3600) |> div(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{div(seconds, 3600)} h #{minutes} min"
  end

  def duration_label(seconds),
    do: "#{div(seconds, 86_400)} d #{seconds |> rem(86_400) |> div(3600)} h"

  @doc """
  A file box with a plus in it, for putting something into a box. Heroicons
  has no such icon, so this is its outline `archive-box` with the handle
  replaced by a plus, drawn to the same rules: a 24 by 24 view box, a 1.5
  stroke with round ends, and the colour of the text around it. Its outer
  shape is the same as `hero-archive-box-solid`, so the two can stand in
  for each other in one place.
  """
  attr :class, :any, default: "size-4"

  def archive_box_plus_icon(assigns) do
    ~H"""
    <svg
      xmlns="http://www.w3.org/2000/svg"
      fill="none"
      viewBox="0 0 24 24"
      stroke-width="1.5"
      stroke="currentColor"
      aria-hidden="true"
      data-icon="archive-box-plus"
      class={@class}
    >
      <path
        stroke-linecap="round"
        stroke-linejoin="round"
        d="m20.25 7.5-.625 10.632a2.25 2.25 0 0 1-2.247 2.118H6.622a2.25 2.25 0 0 1-2.247-2.118L3.75 7.5M12 10.75v6M9 13.75h6M3.375 7.5h17.25c.621 0 1.125-.504 1.125-1.125v-1.5c0-.621-.504-1.125-1.125-1.125H3.375c-.621 0-1.125.504-1.125 1.125v1.5c0 .621.504 1.125 1.125 1.125Z"
      />
    </svg>
    """
  end

  @doc """
  A message that may or may not have arrived, with buttons to send it again
  or drop it. `input` and `hold` are what `Joseph.Sessions.unconfirmed_input/1`
  gives, and `who` is the agent it was for, as the text names it. With
  `terminal?` the text links to the session's page, where the terminal is.
  """
  attr :input, :map, required: true
  attr :hold, :integer, required: true
  attr :who, :string, default: "the task"
  attr :terminal?, :boolean, default: false

  def unconfirmed_message(assigns) do
    ~H"""
    <section
      id={"unconfirmed-#{@input.session_id}"}
      aria-labelledby={"unconfirmed-#{@input.session_id}-heading"}
      class="glass glass-card glass-warm space-y-2.5 p-3.5 text-sm"
    >
      <h2
        id={"unconfirmed-#{@input.session_id}-heading"}
        class="flex items-center gap-2 font-semibold text-warning"
      >
        <.icon name="hero-question-mark-circle-mini" class="size-4 shrink-0" />
        This message may not have arrived
      </h2>
      <pre
        id={"unconfirmed-#{@input.session_id}-body"}
        tabindex="0"
        aria-label="The message"
        class="max-h-40 overflow-auto whitespace-pre-wrap rounded-xl bg-well p-2.5 text-xs text-ink inset-shadow-xs"
      >{@input.body}</pre>
      <p class="text-ink">
        The terminal gave no answer when it was typed in, so it isn't known whether {@who} got it.
        The text may still be in the terminal's input box. Sending it again could repeat it, and
        waits until that box is empty. If you drop it, clear that box first, or the text goes in
        with the next message. Later messages wait until you choose.
      </p>
      <.link
        :if={@terminal?}
        id={"unconfirmed-#{@input.session_id}-terminal"}
        navigate={"/sessions/#{@input.session_id}"}
        class="inline-block underline decoration-ink-faint underline-offset-2"
      >Look at the terminal</.link>
      <div class="flex flex-wrap gap-2">
        <.action
          id={"send-again-#{@input.session_id}"}
          variant="primary"
          phx-click={settle(@input.session_id, @hold, "send_again")}
        >
          <.icon name="hero-arrow-path" class="size-4" /> Send again
        </.action>
        <.action
          id={"drop-#{@input.session_id}"}
          variant="danger"
          phx-click={settle(@input.session_id, @hold, "drop")}
        >
          <.icon name="hero-x-mark" class="size-4" /> Drop
        </.action>
      </div>
    </section>
    """
  end

  defp settle(session_id, hold, action),
    do: resolve(%{session: session_id, hold: hold, action: action, focus: "#message-status"})

  @doc """
  What a button that settles a held message does. The buttons go with the
  answer, so the keyboard's focus moves to `focus`, which is no box, since
  that would open a phone's keyboard.
  """
  def resolve(%{focus: focus} = message) do
    "resolve_message"
    |> JS.push(value: Map.delete(message, :focus))
    |> JS.focus(to: focus)
  end

  @doc """
  Says to a screen reader that a message waits for a choice, or waits. It
  is always on the page, since a live region that appears with its text in
  it may not be read out.
  """
  attr :unconfirmed?, :boolean, required: true
  attr :waiting?, :boolean, required: true
  attr :who, :string, default: "Joseph"

  def message_status(assigns) do
    ~H"""
    <p id="message-status" role="status" aria-label="Held messages" tabindex="-1" class="sr-only">
      <%= cond do %>
        <% @unconfirmed? -> %>
          A message may not have arrived. Choose whether to send it again or drop it.
        <% @waiting? -> %>
          {upcase_first(@who)} has not been able to take a message.
        <% true -> %>
      <% end %>
    </p>
    """
  end

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  @doc """
  A message that has waited a long time, or one sent again that waits, and
  why, with a button to drop it. `waiting` is what
  `Joseph.Sessions.waiting_message/1` gives. A start that waits has no
  message to drop. `who` and `terminal?` are as in `unconfirmed_message/1`.
  """
  attr :session, :map, required: true
  attr :waiting, :map, required: true
  attr :who, :string, default: "the task"
  attr :terminal?, :boolean, default: false

  def waiting_message(assigns) do
    ~H"""
    <section
      id={"waiting-#{@session.id}"}
      aria-labelledby={"waiting-#{@session.id}-heading"}
      class="glass glass-card glass-warm space-y-2.5 p-3.5 text-sm"
    >
      <h2
        id={"waiting-#{@session.id}-heading"}
        class="flex items-center gap-2 font-semibold text-warning"
      >
        <.icon name="hero-exclamation-triangle-mini" class="size-4 shrink-0" />
        {upcase_first(@who)} has not been able to {if @session.status == "starting",
          do: "start",
          else: "take a message"}
      </h2>
      <pre
        :if={@waiting.input}
        id={"waiting-#{@session.id}-body"}
        tabindex="0"
        aria-label="The message"
        class="max-h-40 overflow-auto whitespace-pre-wrap rounded-xl bg-well p-2.5 text-xs text-ink inset-shadow-xs"
      >{@waiting.input.body}</pre>
      <p id={"waiting-#{@session.id}-reason"} class="text-ink">
        {waiting_reason(@waiting.reason)} Nothing is lost, and the server keeps trying.
        <%= if @waiting.input do %>
          If you drop the message, the server never types it in, and later messages go on.
        <% end %>
      </p>
      <.link
        :if={@terminal?}
        id={"waiting-#{@session.id}-terminal"}
        navigate={"/sessions/#{@session.id}"}
        class="inline-block underline decoration-ink-faint underline-offset-2"
      >Look at the terminal</.link>
      <div :if={@waiting.input} class="flex flex-wrap gap-2">
        <.action
          id={"drop-waiting-#{@session.id}"}
          variant="danger"
          phx-click={
            "drop_waiting"
            |> JS.push(value: %{session: @session.id, input: @waiting.input.seq})
            |> JS.focus(to: "#message-status")
          }
        >
          <.icon name="hero-x-mark" class="size-4" /> Drop
        </.action>
      </div>
    </section>
    """
  end

  @doc "Why a message waits, from the reason `Joseph.Sessions.waiting_message/1` gives."
  def waiting_reason("not_started"),
    do: "It isn't known whether the agent started, because the terminal gave no answer."

  def waiting_reason(reason) when reason in ["terminal_timeout", "unreadable"],
    do: "The terminal gives no answer."

  def waiting_reason("draft"),
    do:
      "A message to be sent again waits until the terminal's input box is empty. Clear the " <>
        "box there and don't send what is in it, even if it is the message: the server then " <>
        "types the message in once. A prompt the agent suggests can't be cleared: type " <>
        "something else there and send it, and the message goes in after it."

  def waiting_reason("dialog"),
    do:
      "The terminal shows a prompt, or a screen the server does not know. Answer or close it there."

  def waiting_reason("first_message"),
    do:
      "OpenCode has not yet taken the message it was started with, and later ones wait for " <>
        "that. If it stays so, OpenCode may not have loaded the server's plugin, which sends " <>
        "that message and keeps the task to its model. Don't type in the terminal then: cancel " <>
        "the task and start a new one."

  def waiting_reason("policy"),
    do:
      "The agent has to be started again, and the policy in AGENTS.md cannot be read, so " <>
        "the server does not know which of its tools must ask first. The message goes in " <>
        "once the file is mended. A file that lost its list of connectors counts as one that " <>
        "cannot be read."

  def waiting_reason("gate_off"),
    do:
      "The agent has to be started again, and Claude Code's managed settings on this machine " <>
        "switch off the hook that asks you before a connector is used. The message goes in " <>
        "once those settings are changed."

  def waiting_reason(_reason), do: nil

  @doc """
  Settles a message from the buttons of `unconfirmed_message/1`, on behalf
  of the logged-in `device`. Returns `{:ok, message}` or `{:error, message}`.
  """
  def resolve_message(%{"session" => id, "hold" => hold, "action" => action}, device)
      when action in ["send_again", "drop"] do
    meta = %{sender: "user", device: device.id}

    case Joseph.Sessions.answered(fn ->
           Joseph.Sessions.resolve_input(id, hold, action, meta)
         end) do
      {:ok, _input} when action == "send_again" ->
        {:ok, "The message goes in again once the terminal's input box is empty."}

      {:ok, _input} ->
        {:ok, "Dropped. Nothing was taken out of the terminal's input box."}

      {:error, :settled} ->
        {:error, "That message has already been settled."}

      {:error, :unanswered} ->
        {:error,
         "The session did not answer in time. If the message is still here in a moment, choose again."}

      {:error, _} ->
        {:error, "The message could not be settled."}
    end
  end

  @doc """
  Drops a message from the button of `waiting_message/1`, on behalf of the
  logged-in `device`. Returns `{:ok, message}` or `{:error, message}`.
  """
  def drop_waiting(%{"session" => id, "input" => seq}, device) when is_integer(seq) do
    meta = %{sender: "user", device: device.id, reason: "dropped_by_user"}

    case Joseph.Sessions.answered(fn -> Joseph.Sessions.drop_waiting(id, seq, meta) end) do
      {:ok, _input} ->
        {:ok, "Dropped. Nothing was taken out of the terminal's input box."}

      {:error, :settled} ->
        {:error, "Too late to drop: that message has already gone in or been settled."}

      {:error, :unanswered} ->
        {:error,
         "The session did not answer in time. If the message is still here in a moment, choose again."}

      {:error, _} ->
        {:error, "The message could not be dropped."}
    end
  end

  @doc """
  Answers a permission request from the `allow` and `deny` buttons of
  `permission/1`, on behalf of the logged-in `device`. Returns `:ok` or
  `{:error, message}`, also when the session gives no answer in time.
  """
  def answer_permission(decision, %{"session" => session_id, "request" => request}, device)
      when decision in ["allow", "deny"] do
    answer =
      if decision == "allow", do: :allow, else: {:deny, "The user refused this in Joseph."}

    meta = %{sender: "user", device: device.id}

    request = String.to_integer(request)

    case Joseph.Sessions.answered(fn ->
           Joseph.Sessions.answer_permission(session_id, request, answer, meta)
         end) do
      :ok ->
        :ok

      {:error, :unanswered} ->
        {:error,
         "The task did not answer in time, so your answer may or may not have gone in. If the request is still here in a moment, answer it again."}

      {:error, :not_pending} ->
        {:error, "That request has already been settled."}

      {:error, :prompt_gone} ->
        {:error, "The prompt is no longer on the agent's screen."}

      {:error, {:not_delivered, :unverifiable}} ->
        {:error,
         "This prompt can't be checked exactly against the agent's screen and log, so answer it in the agent's terminal."}

      {:error, {:not_delivered, :target_changed}} ->
        {:error,
         "The link in this prompt now points somewhere else than when it was asked. Answer it in the agent's terminal."}

      {:error, {:not_delivered, :not_once}} ->
        {:error,
         "The prompt in the agent's terminal has an answer other than \"Yes\" (once) selected. Answer it there."}

      {:error, {:not_delivered, :other_dialog}} ->
        {:error,
         "The agent's terminal is showing a different prompt. Answer it there, or try again."}

      {:error, {:not_delivered, _}} ->
        {:error,
         "The answer could not be typed into the agent's terminal. Try again, or answer it there."}

      {:error, _} ->
        {:error, "The request could not be answered."}
    end
  end
end
