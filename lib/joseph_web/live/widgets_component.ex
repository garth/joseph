defmodule JosephWeb.WidgetsComponent do
  @moduledoc """
  The widgets button in the header and the overlay it opens over the page,
  with a card for each widget (`Joseph.Widgets`, drawn by
  `JosephWeb.WidgetComponents`). On a wide screen the overlay is a panel
  under the header; on a phone it is a sheet from the bottom.

  `JosephWeb.Layouts.app/1` renders it, so every page has it. As with the
  usage panel, the overlay is a non-modal dialog rendered through a portal
  at the end of `body`, so the header's glass neither clips nor positions
  it. The button, Esc, a click outside it and its close button open and
  close it, and the `WidgetsPanel` hook (`assets/js/widgets.js`) moves the
  focus into it when it opens and back to the button when it closes. The
  widgets are read only while it is open, and a change to one widget reads
  that widget alone.

  The button carries a dot while a widget has changed since the user last
  looked (`Joseph.Widgets.marks/0`). That is kept for the user, not for
  the browser, so a look on one device clears the dot on all of them.
  Opening and closing the overlay both count as a look, a close only at
  the last change the overlay drew. The dot is not
  the only sign: the button's label says it too, and a polite live region
  says so once when the dot appears. While the overlay is open, a card
  that changed since the look before carries a "Changed" chip.

  The Arrange button in the overlay's header turns on Arrange mode, where
  each card has buttons to move it up or down, to make it wide (both
  columns on a wide screen), to
  hide it and to delete it (after a second press that confirms), and on a
  desktop a grip to drag it by (the `WidgetsArrange` hook). Hidden and
  deleted widgets are listed in folded sections at the end, with Show and
  Restore. Every change goes through `Joseph.Widgets.UserActions`, which
  writes `layout.json` or `.deleted/`, records it in Joseph's log, and
  for a delete tells Joseph. After each change the server says what
  happened in the polite live region `#widgets-status` and tells the hook
  where the focus goes (`widgets:focus`), because a card that moves is
  drawn again elsewhere. Each card's "Ask Joseph" button closes the
  overlay and puts a line that names the widget in the conversation's
  message box (`widgets:ask`, handled in `assets/js/widgets.js`), which
  sends nothing by itself.

  `on_mount/4`, in the `:device` live_session, subscribes the page to the
  widgets topic and passes changes on to the component, passes the
  device's id on for the record of the user's changes, and opens the
  overlay when the address has `widgets=1`.
  """

  use JosephWeb, :live_component

  alias Joseph.Widgets
  alias Joseph.Widgets.{UserActions, Widget}

  import JosephWeb.JosephComponents, only: [elapsed: 1]
  import JosephWeb.WidgetComponents, only: [card: 1, dom_id: 1]

  @id "widgets-menu"
  @tick :timer.minutes(1)

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc """
  `on_mount` for the pages of a logged-in device: passes changes to the
  widgets and their marks to the component, and opens the overlay for
  `widgets=1`.
  """
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      Widgets.subscribe()

      case socket.assigns[:current_device] do
        %{id: device} -> send_update(__MODULE__, id: @id, device: device)
        _ -> :ok
      end

      if open_param?(params), do: send_update(__MODULE__, id: @id, open: true)
      {:cont, attach_hook(socket, :widgets_panel, :handle_info, &changed/2)}
    else
      {:cont, socket}
    end
  end

  defp open_param?(%{"widgets" => value}), do: value in ["1", "open", "true"]
  defp open_param?(_params), do: false

  defp changed({:widget_changed, id}, socket) do
    send_update(__MODULE__, id: @id, changed: id)
    {:halt, socket}
  end

  defp changed(:widgets_arranged, socket) do
    send_update(__MODULE__, id: @id, changed: :layout)
    {:halt, socket}
  end

  defp changed({:widget_marks, marks}, socket) do
    send_update(__MODULE__, id: @id, marks: marks)
    {:halt, socket}
  end

  defp changed(_message, socket), do: {:cont, socket}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       widgets: [],
       looked_at: nil,
       marks: nil,
       unseen: false,
       now: DateTime.utc_now(),
       zone: "Etc/UTC",
       timer: nil,
       device: nil,
       arranging: false,
       deleted: [],
       confirm: nil,
       sections: MapSet.new(),
       status: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :changed, :marks, :tick]))

    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open ->
          open(socket)

        assigns[:changed] && socket.assigns.open ->
          reload(socket, assigns.changed)

        assigns[:marks] ->
          put_marks(socket, assigns.marks)

        assigns[:tick] && socket.assigns.open ->
          socket |> assign(:now, DateTime.utc_now()) |> tick()

        socket.assigns.marks == nil ->
          put_marks(socket, Widgets.marks())

        true ->
          socket
      end

    {:ok, socket}
  end

  @impl true
  # The button sends "open" or "close" for the state it was drawn in, never
  # a toggle: a tap on it while the overlay is open is also a click away
  # from the panel, which sends "close" first, and a toggle after that
  # would open it again.
  def handle_event("open", _params, socket), do: {:noreply, open(socket)}

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  # Arrange mode ------------------------------------------------------------

  def handle_event("arrange", _params, socket) do
    {:noreply,
     socket
     |> assign(arranging: true, confirm: nil)
     |> say(
       "Arrange mode. Move, resize, hide or delete widgets with the buttons on each card. " <>
         "Changes are saved at once."
     )}
  end

  def handle_event("done", _params, socket) do
    {:noreply, socket |> assign(arranging: false, confirm: nil) |> say("Done arranging.")}
  end

  def handle_event("move", %{"id" => id, "dir" => dir}, socket) when dir in ["up", "down"] do
    direction = String.to_existing_atom(dir)
    before = position(socket.assigns.widgets, id)

    socket =
      arrange(socket, [{:move, id, direction}], fn socket ->
        {at, count} = position(socket.assigns.widgets, id)

        text =
          cond do
            {at, count} == before and direction == :up -> "#{title(socket, id)} is already first."
            {at, count} == before -> "#{title(socket, id)} is already last."
            true -> "#{title(socket, id)} moved #{dir}, now #{at} of #{count}."
          end

        socket |> say(text) |> focus("##{dom_id(id)}-#{dir}")
      end)

    {:noreply, socket}
  end

  # From the drag hook: the place among the shown widgets, from 0.
  def handle_event("move_to", %{"id" => id, "index" => index}, socket) when is_integer(index) do
    socket =
      arrange(socket, [{:move_to, id, index}], fn socket ->
        {at, count} = position(socket.assigns.widgets, id)

        socket
        |> say("#{title(socket, id)} moved, now #{at} of #{count}.")
        |> focus("#" <> dom_id(id))
      end)

    {:noreply, socket}
  end

  def handle_event("width", %{"id" => id, "width" => width}, socket)
      when width in ["half", "full"] do
    socket =
      arrange(socket, [{:set, id, %{width: width}}], fn socket ->
        words =
          if width == "full",
            do: "now wide, across both columns on a wide screen",
            else: "now half width on a wide screen"

        socket |> say("#{title(socket, id)} is #{words}.") |> focus("##{dom_id(id)}-width")
      end)

    {:noreply, socket}
  end

  def handle_event("hide", %{"id" => id}, socket) do
    socket =
      arrange(socket, [{:set, id, %{hidden: true}}], fn socket ->
        socket
        |> say("#{title(socket, id)} hidden. It is listed under Hidden, with Show.")
        |> focus("#widgets-hidden-toggle")
      end)

    {:noreply, socket}
  end

  def handle_event("show", %{"id" => id}, socket) do
    socket =
      arrange(socket, [{:set, id, %{hidden: false}}], fn socket ->
        {at, count} = position(socket.assigns.widgets, id)

        socket
        |> say("#{title(socket, id)} shown, at #{at} of #{count}.")
        |> focus("#" <> dom_id(id))
      end)

    {:noreply, socket}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> assign(:confirm, id)
     |> focus("##{dom_id(id)}-keep")}
  end

  def handle_event("keep", %{"id" => id}, socket) do
    {:noreply, socket |> assign(:confirm, nil) |> focus("##{dom_id(id)}-delete")}
  end

  # Only the widget that is waiting for its confirmation is deleted, by a
  # device that can still log in.
  def handle_event("confirm_delete", %{"id" => id}, socket) do
    name = title(socket, id)

    socket =
      case device_check(socket) && socket.assigns.confirm == id &&
             UserActions.delete(id, socket.assigns.device) do
        nil ->
          logged_out(socket)

        false ->
          socket |> assign(:confirm, nil) |> say("Choose Delete on #{name} first.")

        {:ok, _where} ->
          socket
          |> assign(:confirm, nil)
          |> load()
          |> say("#{name} deleted, and Joseph has been told. Restore it from Deleted.")
          |> focus("#widgets-deleted-toggle")

        {:error, _reason} ->
          socket |> assign(:confirm, nil) |> load() |> say("#{name} could not be deleted.")
      end

    {:noreply, socket}
  end

  def handle_event("restore", %{"id" => id}, socket) do
    socket =
      case device_check(socket) && UserActions.restore(id, socket.assigns.device) do
        nil ->
          logged_out(socket)

        {:ok, widget} ->
          name = (widget.spec && widget.spec["title"]) || id

          socket
          |> load()
          |> say("#{name} restored.")
          |> focus("#" <> dom_id(id))

        {:error, {:exists, _}} ->
          socket |> load() |> say("A widget #{id} is in use already, so it cannot be restored.")

        {:error, _reason} ->
          socket |> load() |> say("#{id} could not be restored.")
      end

    {:noreply, socket}
  end

  def handle_event("section", %{"section" => section}, socket)
      when section in ["hidden", "deleted"] do
    sections = socket.assigns.sections

    sections =
      if MapSet.member?(sections, section),
        do: MapSet.delete(sections, section),
        else: MapSet.put(sections, section)

    {:noreply, assign(socket, :sections, sections)}
  end

  # "Ask Joseph about this": the overlay closes and the page puts a line
  # naming the widget in the conversation's message box. Nothing is sent.
  def handle_event("ask", %{"id" => id}, socket) do
    text =
      case title(socket, id) do
        ^id -> "About the widget `#{id}`: "
        name -> "About the widget `#{id}` (#{name}): "
      end

    {:noreply, socket |> close() |> push_event("widgets:ask", %{text: text})}
  end

  # Applies the user's changes; `after_fun` says what happened and where
  # the focus goes, once the widgets are read again.
  defp arrange(socket, changes, after_fun) do
    case device_check(socket) && UserActions.arrange(changes, socket.assigns.device) do
      nil ->
        logged_out(socket)

      {:ok, widgets} ->
        socket |> assign(widgets: widgets, now: DateTime.utc_now()) |> after_fun.()

      {:error, {:not_found, id}} ->
        socket |> load() |> say("#{id} is no longer there.")

      {:error, {:hidden, id}} ->
        socket |> load() |> say("#{title(socket, id)} is hidden. Show it first.")

      {:error, _reason} ->
        socket |> load() |> say("That change could not be saved.")
    end
  end

  # A change is made only for a device that can still log in, checked at
  # each event: one logged out since the page opened is refused, even
  # before its page is closed. `nil` when it cannot.
  defp device_check(socket) do
    if Joseph.Auth.active_device?(socket.assigns.device), do: true, else: nil
  end

  defp logged_out(socket) do
    socket
    |> assign(:confirm, nil)
    |> say("This device is logged out, so nothing was changed.")
  end

  # Where a shown widget is, counted from 1, and how many are shown.
  defp position(widgets, id) do
    shown = Enum.reject(widgets, & &1.hidden)
    {(Enum.find_index(shown, &(&1.id == id)) || -1) + 1, length(shown)}
  end

  defp title(socket, id) do
    case Enum.find(socket.assigns.widgets, &(&1.id == id)) do
      %Widget{spec: %{"title" => title}} -> title
      _ -> Enum.find_value(socket.assigns.deleted, id, &(&1.id == id && &1.title)) || id
    end
  end

  # The live region is cleared and set in one change, which a screen
  # reader may not hear when the same words come twice; a counter that is
  # not read keeps each message apart.
  defp say(socket, text),
    do: assign(socket, :status, {text, System.unique_integer([:positive])})

  defp focus(socket, selector), do: push_event(socket, "widgets:focus", %{to: selector})

  # A look: the cards that changed since the look before are marked, and
  # the dot goes on every device.
  defp open(socket) do
    looked_at = (socket.assigns.marks || Widgets.marks()).seen_at
    marks = if connected?(socket), do: Widgets.mark_seen(), else: socket.assigns.marks

    socket
    |> assign(open: true, looked_at: looked_at)
    |> put_marks(marks)
    |> load()
    |> tick()
  end

  # A close is a look at the widgets as the overlay last drew them: up to
  # the last change this page has had word of, not up to now, since a
  # change whose word is still on its way here was never drawn.
  defp close(socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)

    marks =
      if socket.assigns.open,
        do: Widgets.mark_seen(socket.assigns.marks && socket.assigns.marks.changed_at),
        else: socket.assigns.marks

    socket
    |> assign(
      open: false,
      widgets: [],
      deleted: [],
      timer: nil,
      arranging: false,
      confirm: nil,
      status: nil
    )
    |> put_marks(marks)
  end

  defp load(socket) do
    assign(socket,
      widgets: Widgets.list(),
      deleted: Widgets.deleted(),
      now: DateTime.utc_now(),
      zone: elem(Joseph.Schedules.Zone.of_user(), 0)
    )
  end

  # Word of a change, while open. A change to one widget that is shown
  # reads that widget alone, in its place, and a change to the arrangement
  # puts the widgets in their new order without reading their files. Only
  # a widget that came or went reads them all again, with the deleted ones.
  defp reload(socket, :layout) do
    assign(socket, widgets: Widgets.arranged(socket.assigns.widgets), now: DateTime.utc_now())
  end

  defp reload(socket, id) when is_binary(id) do
    widgets = socket.assigns.widgets

    with %Widget{} = old <- Enum.find(widgets, &(&1.id == id)),
         {:ok, widget} <- Widgets.get(id) do
      widget = %{widget | width: old.width, hidden: old.hidden}

      assign(socket,
        widgets: Enum.map(widgets, &if(&1.id == id, do: widget, else: &1)),
        now: DateTime.utc_now()
      )
    else
      _ -> load(socket)
    end
  end

  defp put_marks(socket, nil), do: socket

  defp put_marks(socket, marks),
    do: assign(socket, marks: marks, unseen: Widgets.unseen?(marks))

  # While open, the cards are drawn again each minute, so that a card that
  # has gone stale shows it.
  defp tick(socket) do
    if connected?(socket) do
      if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)

      assign(
        socket,
        :timer,
        send_update_after(self(), __MODULE__, %{id: @id, tick: true}, @tick)
      )
    else
      socket
    end
  end

  defp fresh?(%Widget{} = widget, looked_at) do
    case Widget.changed_at(widget) do
      nil -> false
      at -> looked_at == nil or DateTime.compare(at, looked_at) == :gt
    end
  end

  @impl true
  def render(assigns) do
    # The dot shows only while the overlay is closed: an open overlay is
    # the news itself.
    shown = Enum.reject(assigns.widgets, & &1.hidden)

    assigns =
      assign(assigns,
        dot: assigns.unseen and not assigns.open,
        shown: shown,
        count: length(shown),
        hidden: Enum.filter(assigns.widgets, & &1.hidden),
        can_arrange: assigns.widgets != [] or assigns.deleted != []
      )

    ~H"""
    <div
      id={@id}
      class="contents"
      phx-window-keydown={@open && JS.push("close", target: @myself)}
      phx-key={@open && "Escape"}
    >
      <button
        type="button"
        id="widgets-toggle"
        title={if(@dot, do: "Widgets: changes you have not seen", else: "Widgets")}
        aria-label={if(@dot, do: "Widgets, with changes you have not seen", else: "Widgets")}
        aria-haspopup="dialog"
        aria-expanded={to_string(@open)}
        aria-controls={@open && "widgets-panel"}
        phx-click={JS.push(if(@open, do: "close", else: "open"), target: @myself)}
        class={["glass-btn glass-btn-quiet glass-btn-icon relative", @open && "widgets-open"]}
      >
        <.icon name="hero-squares-2x2" class="size-5" />
        <span :if={@dot} id="widgets-dot" class="widgets-dot" aria-hidden="true"></span>
      </button>
      <span id="widgets-news" class="sr-only" aria-live="polite">
        {if @dot, do: "Widgets have changes you have not seen."}
      </span>

      <.portal id="widgets-portal" target="body">
        <div :if={@open} id="widgets-layer">
          <div id="widgets-scrim" class="widgets-scrim glass-scrim" aria-hidden="true"></div>
          <section
            id="widgets-panel"
            role="dialog"
            aria-labelledby="widgets-title"
            phx-hook="WidgetsPanel"
            data-anchor="widgets-toggle"
            data-arranging={@arranging && "true"}
            phx-click-away={JS.push("close", target: @myself)}
            class="widgets-panel glass glass-sheet"
          >
            <header id="widgets-head" class="widgets-head">
              <div class="widgets-grip" aria-hidden="true"></div>
              <div class="flex items-center gap-3">
                <span class="grid size-10 shrink-0 place-items-center rounded-xl bg-fill">
                  <.icon name="hero-squares-2x2" class="size-5" />
                </span>
                <div class="min-w-0 flex-1">
                  <h2
                    id="widgets-title"
                    tabindex="-1"
                    class="text-lg font-bold tracking-tight focus:outline-none"
                  >
                    Widgets
                  </h2>
                </div>
                <button
                  :if={@can_arrange}
                  type="button"
                  id="widgets-arrange"
                  aria-pressed={to_string(@arranging)}
                  title={if(@arranging, do: "Finish arranging", else: "Arrange the widgets")}
                  phx-click={JS.push(if(@arranging, do: "done", else: "arrange"), target: @myself)}
                  class={["glass-btn", @arranging && "glass-btn-primary"]}
                >
                  <.icon
                    name={if(@arranging, do: "hero-check", else: "hero-arrows-up-down")}
                    class="size-4"
                  />
                  <span>{if @arranging, do: "Done", else: "Arrange"}</span>
                </button>
                <button
                  type="button"
                  id="widgets-close"
                  aria-label="Close widgets"
                  title="Close"
                  phx-click={JS.push("close", target: @myself)}
                  class="glass-btn glass-btn-quiet glass-btn-icon"
                >
                  <.icon name="hero-x-mark" class="size-5" />
                </button>
              </div>
              <p id="widgets-status" class="sr-only" role="status" aria-live="polite">
                <span :if={@status} id={"widgets-status-#{elem(@status, 1)}"}>
                  {elem(@status, 0)}
                </span>
              </p>
            </header>

            <div id="widgets-body" class="widgets-body">
              <p :if={@arranging} id="widgets-arrange-help" class="mb-3 text-sm text-ink-muted">
                Move, resize, hide or delete widgets with the buttons on each card<span class="widgets-drag-hint">, or drag a card by its grip</span>. Changes are saved at once.
              </p>

              <p :if={@widgets == []} id="widgets-empty" class="text-sm text-ink-muted">
                No widgets yet. Ask Joseph for one, such as today's calories against a target, or
                whether a build is passing.
              </p>
              <p
                :if={@widgets != [] and @shown == [] and not @arranging}
                id="widgets-all-hidden"
                class="text-sm text-ink-muted"
              >
                Every widget is hidden. Choose Arrange to show them again.
              </p>

              <div
                :if={@shown != []}
                id="widgets-grid"
                class="widgets-grid"
                phx-hook={@arranging && "WidgetsArrange"}
                data-target={"##{@id}"}
              >
                <.card
                  :for={{widget, i} <- Enum.with_index(@shown)}
                  widget={widget}
                  now={@now}
                  zone={@zone}
                  fresh={fresh?(widget, @looked_at)}
                  arranging={@arranging}
                >
                  <:actions>
                    <button
                      type="button"
                      id={"#{dom_id(widget.id)}-ask"}
                      aria-label={"Ask Joseph about #{name(widget)}"}
                      title="Ask Joseph about this"
                      phx-click={JS.push("ask", value: %{id: widget.id}, target: @myself)}
                      class="glass-btn glass-btn-quiet glass-btn-icon widget-ask"
                    >
                      <.icon name="hero-chat-bubble-oval-left-ellipsis" class="size-4.5" />
                    </button>
                  </:actions>
                  <:tools :if={@arranging}>
                    <.arrange_tools
                      widget={widget}
                      first={i == 0}
                      last={i == @count - 1}
                      confirm={@confirm == widget.id}
                      myself={@myself}
                    />
                  </:tools>
                </.card>
              </div>

              <p
                :if={not @arranging and @hidden != [] and @shown != []}
                id="widgets-hidden-note"
                class="mt-3 text-xs text-ink-muted"
              >
                {hidden_note(length(@hidden))}
              </p>

              <.folded
                :if={@arranging and @hidden != []}
                id="widgets-hidden"
                section="hidden"
                label="Hidden"
                count={length(@hidden)}
                open={MapSet.member?(@sections, "hidden")}
                myself={@myself}
              >
                <li
                  :for={widget <- @hidden}
                  id={"widgets-hidden-#{widget.id}"}
                  class="widgets-folded-row glass-solid"
                >
                  <.icon name="hero-eye-slash" class="size-4 shrink-0 text-ink-muted" />
                  <span class="min-w-0 flex-1 truncate">{name(widget)}</span>
                  <button
                    type="button"
                    id={"#{dom_id(widget.id)}-show"}
                    aria-label={"Show #{name(widget)}"}
                    phx-click={JS.push("show", value: %{id: widget.id}, target: @myself)}
                    class="glass-btn"
                  >
                    <.icon name="hero-eye" class="size-4" /> Show
                  </button>
                </li>
              </.folded>

              <.folded
                :if={@arranging and @deleted != []}
                id="widgets-deleted"
                section="deleted"
                label="Deleted"
                count={length(@deleted)}
                open={MapSet.member?(@sections, "deleted")}
                myself={@myself}
              >
                <li
                  :for={gone <- @deleted}
                  id={"widgets-deleted-#{gone.id}"}
                  class="widgets-folded-row glass-solid"
                >
                  <.icon name="hero-trash" class="size-4 shrink-0 text-ink-muted" />
                  <span class="min-w-0 flex-1">
                    <span class="block truncate">{gone.title || gone.id}</span>
                    <span :if={gone.deleted_at} class="block text-xs text-ink-muted">
                      Deleted
                      <.elapsed id={"widgets-deleted-#{gone.id}-age"} from={gone.deleted_at} /> ago
                    </span>
                  </span>
                  <button
                    type="button"
                    id={"#{dom_id(gone.id)}-restore"}
                    aria-label={"Restore #{gone.title || gone.id}"}
                    phx-click={JS.push("restore", value: %{id: gone.id}, target: @myself)}
                    class="glass-btn"
                  >
                    <.icon name="hero-arrow-uturn-left" class="size-4" /> Restore
                  </button>
                </li>
              </.folded>
            </div>
          </section>
        </div>
      </.portal>
    </div>
    """
  end

  defp hidden_note(1), do: "1 widget is hidden. Choose Arrange to show it again."
  defp hidden_note(n), do: "#{n} widgets are hidden. Choose Arrange to show them again."

  defp name(%Widget{spec: %{"title" => title}}), do: title
  defp name(%Widget{id: id}), do: id

  attr :widget, Widget, required: true
  attr :first, :boolean, required: true
  attr :last, :boolean, required: true
  attr :confirm, :boolean, required: true
  attr :myself, :any, required: true

  # The buttons on a card in Arrange mode. Move up and down stay in the
  # page at either end, marked aria-disabled, so that the focus is not
  # lost when a card reaches the top or the bottom.
  defp arrange_tools(%{confirm: true} = assigns) do
    ~H"""
    <div
      id={"#{dom_id(@widget.id)}-confirm"}
      role="group"
      aria-labelledby={"#{dom_id(@widget.id)}-confirm-text"}
      class="widget-tools widget-confirm"
    >
      <p id={"#{dom_id(@widget.id)}-confirm-text"} class="min-w-0 flex-1 text-sm">
        Delete <strong>{name(@widget)}</strong>? You can restore it from Deleted.
      </p>
      <div class="flex gap-1.5">
        <button
          type="button"
          id={"#{dom_id(@widget.id)}-keep"}
          phx-click={JS.push("keep", value: %{id: @widget.id}, target: @myself)}
          class="glass-btn"
        >
          Keep
        </button>
        <button
          type="button"
          id={"#{dom_id(@widget.id)}-confirm-delete"}
          aria-describedby={"#{dom_id(@widget.id)}-confirm-text"}
          phx-click={JS.push("confirm_delete", value: %{id: @widget.id}, target: @myself)}
          class="glass-btn glass-btn-danger"
        >
          <.icon name="hero-trash" class="size-4" /> Delete
        </button>
      </div>
    </div>
    """
  end

  defp arrange_tools(assigns) do
    assigns =
      assign(assigns, full: Widget.width(assigns.widget) == "full", name: name(assigns.widget))

    ~H"""
    <div
      id={"#{dom_id(@widget.id)}-tools"}
      role="group"
      aria-label={"Arrange #{@name}"}
      class="widget-tools"
    >
      <span
        class="widget-drag"
        data-drag-handle
        draggable="true"
        title="Drag to move"
        aria-hidden="true"
      >
        <.icon name="hero-bars-3" class="size-4" />
      </span>
      <button
        type="button"
        id={"#{dom_id(@widget.id)}-up"}
        aria-label={"Move #{@name} up"}
        title="Move up"
        aria-disabled={@first && "true"}
        phx-click={JS.push("move", value: %{id: @widget.id, dir: "up"}, target: @myself)}
        class="glass-btn glass-btn-icon"
      >
        <.icon name="hero-chevron-up" class="size-4.5" />
      </button>
      <button
        type="button"
        id={"#{dom_id(@widget.id)}-down"}
        aria-label={"Move #{@name} down"}
        title="Move down"
        aria-disabled={@last && "true"}
        phx-click={JS.push("move", value: %{id: @widget.id, dir: "down"}, target: @myself)}
        class="glass-btn glass-btn-icon"
      >
        <.icon name="hero-chevron-down" class="size-4.5" />
      </button>
      <button
        type="button"
        id={"#{dom_id(@widget.id)}-width"}
        aria-pressed={to_string(@full)}
        aria-label={"Wide, #{@name}"}
        title="Wide: take both columns on a wide screen"
        phx-click={
          JS.push("width",
            value: %{id: @widget.id, width: if(@full, do: "half", else: "full")},
            target: @myself
          )
        }
        class={["glass-btn widget-width", @full && "widget-pressed"]}
      >
        <.icon
          name={if(@full, do: "hero-check", else: "hero-arrows-right-left")}
          class="size-4"
        /> Wide
      </button>
      <button
        type="button"
        id={"#{dom_id(@widget.id)}-hide"}
        aria-label={"Hide #{@name}"}
        title="Hide"
        phx-click={JS.push("hide", value: %{id: @widget.id}, target: @myself)}
        class="glass-btn ml-auto"
      >
        <.icon name="hero-eye-slash" class="size-4" /> Hide
      </button>
      <button
        type="button"
        id={"#{dom_id(@widget.id)}-delete"}
        aria-label={"Delete #{@name}"}
        title="Delete"
        phx-click={JS.push("delete", value: %{id: @widget.id}, target: @myself)}
        class="glass-btn glass-btn-danger"
      >
        <.icon name="hero-trash" class="size-4" /> Delete
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :section, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :open, :boolean, required: true
  attr :myself, :any, required: true
  slot :inner_block, required: true

  # A folded list at the end of the overlay: Hidden or Deleted.
  defp folded(assigns) do
    ~H"""
    <section id={@id} class="widgets-folded" aria-labelledby={"#{@id}-toggle"}>
      <h3>
        <button
          type="button"
          id={"#{@id}-toggle"}
          aria-expanded={to_string(@open)}
          aria-controls={"#{@id}-list"}
          phx-click={JS.push("section", value: %{section: @section}, target: @myself)}
          class="widgets-folded-toggle"
        >
          <.icon
            name="hero-chevron-right"
            class={if(@open, do: "size-4 rotate-90", else: "size-4")}
          />
          <span>{@label}</span>
          <span class="glass-chip">{@count}</span>
        </button>
      </h3>
      <ul id={"#{@id}-list"} hidden={!@open} class="mt-2 space-y-2">
        {render_slot(@inner_block)}
      </ul>
    </section>
    """
  end
end
