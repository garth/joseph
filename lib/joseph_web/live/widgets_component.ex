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
  widgets are read only while it is open.

  The button carries a dot while a widget has changed since the user last
  looked (`Joseph.Widgets.marks/0`). That is kept for the user, not for
  the browser, so a look on one device clears the dot on all of them.
  Opening and closing the overlay both count as a look. The dot is not
  the only sign: the button's label says it too, and a polite live region
  says so once when the dot appears. While the overlay is open, a card
  that changed since the look before carries an "Updated" chip.

  `on_mount/4`, in the `:device` live_session, subscribes the page to the
  widgets topic and passes changes on to the component, and opens the
  overlay when the address has `widgets=1`.
  """

  use JosephWeb, :live_component

  alias Joseph.Widgets
  alias Joseph.Widgets.Widget

  import JosephWeb.WidgetComponents, only: [card: 1]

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
       timer: nil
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
          load(socket)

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

  defp close(socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
    marks = if socket.assigns.open, do: Widgets.mark_seen(), else: socket.assigns.marks

    socket
    |> assign(open: false, widgets: [], timer: nil)
    |> put_marks(marks)
  end

  defp load(socket) do
    assign(socket,
      widgets: Widgets.list(),
      now: DateTime.utc_now(),
      zone: elem(Joseph.Schedules.Zone.of_user(), 0)
    )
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
    assigns = assign(assigns, :dot, assigns.unseen and not assigns.open)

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
                  <p class="text-xs font-medium uppercase tracking-[0.14em] text-ink-muted">
                    Kept up to date by Joseph
                  </p>
                </div>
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
            </header>

            <div id="widgets-body" class="widgets-body">
              <p :if={@widgets == []} id="widgets-empty" class="text-sm text-ink-muted">
                No widgets yet. Ask Joseph for one, such as today's calories against a target, or
                whether a build is passing.
              </p>

              <div :if={@widgets != []} id="widgets-grid" class="widgets-grid">
                <.card
                  :for={widget <- @widgets}
                  widget={widget}
                  now={@now}
                  zone={@zone}
                  fresh={fresh?(widget, @looked_at)}
                />
              </div>
            </div>
          </section>
        </div>
      </.portal>
    </div>
    """
  end
end
