defmodule JosephWeb.OverlayComponents do
  @moduledoc """
  The shell of an overlay that a header button opens, shared by the
  workspaces overlay (`JosephWeb.WorkspacesComponent`) and the history
  overlay (`JosephWeb.HistoryComponent`).

  A LiveComponent needs one static tag at its root, so the component
  draws that itself, a `div` with `class="contents"` and the attributes
  of `root_attrs/2`, which close the overlay on Esc while it is open, and
  `overlay/1` inside it draws the rest: the header button, which sends
  `open` or `close` for the state it was drawn in, never a toggle (a tap
  on it while the overlay is open is also a click away, which sends
  `close` first); and, in a portal at the end of `body`, a non-modal
  dialog with a fixed header (an icon, the title, a summary line, the
  overlay's own buttons and a close button) above a body that scrolls.
  It takes the widgets overlay's classes: under the header on a wide
  screen, a sheet from the bottom over a scrim on a phone, and it rises
  into place only when reduced motion is not asked for. A click outside
  it closes it. Closing hides it on the page at once, before the server
  has answered.

  The `OverlayPanel` hook (`assets/js/overlay.js`) moves the focus to the
  title when the overlay opens and back to the header button when it
  closes, or, on a phone, where that button is hidden and the menu opened
  the overlay, to the menu button.

  An overlay with a detail view (one memory out of the list, say) gives
  `back` while it shows one. The header then has a back button
  (`<name>-back`) before the title, which sends `back` to the component,
  and Esc sends `back` too (`root_attrs/3`). The `OverlayBack` hook on
  that button (`assets/js/overlay.js`) puts the detail view on the stack
  of what is open (`assets/js/viewers.js`) above the overlay, so the
  Android app's Back and a phone browser's back gesture go from the
  detail view to the list, and only then close the overlay. Going back
  puts the focus on the row the detail view was opened from
  (`back_focus`). The overlays do not write their state to the address,
  so the browser's own Back button on a desktop leaves the page as
  before.

  What an action did is said in a status line in the fixed header
  (`<name>-status`), since a component's flash never reaches the page.
  The component keeps it in a `:status` assign, set with `say/3`, and
  passes it to `overlay/1` as `status`.

  Every id is the overlay's `name` and a suffix: `<name>-toggle`,
  `<name>-portal`, `<name>-layer`, `<name>-scrim`, `<name>-panel`,
  `<name>-head`, `<name>-back`, `<name>-title`, `<name>-summary`,
  `<name>-status`, `<name>-close` and `<name>-body`.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  The attributes of the component's root: Esc sends `close` to `target`
  while the overlay is open, or `back` while it shows a detail view, and
  nothing listens while it is closed.

  `back` is the back button's label, as given to `overlay/1`, or nil
  while no detail view is shown. Both Esc and the button send it as
  `from`, so that the component can ignore a second `back` sent from the
  same step: on a touch screen with a keyboard, Esc also reaches the
  button through the browser's CloseWatcher (`viewers.js`).
  """
  def root_attrs(open, target, back \\ nil) do
    push =
      if back,
        do: JS.push("back", value: %{from: back}, target: target),
        else: JS.push("close", target: target)

    %{"phx-window-keydown" => open && push, "phx-key" => open && "Escape"}
  end

  @doc """
  Puts what an action did in the component's `:status`, for the status
  line `overlay/1` draws: `kind` is `:info` or `:error`.
  """
  def say(socket, kind, text) when kind in [:info, :error],
    do: Phoenix.Component.assign(socket, :status, {kind, text})

  @doc """
  The attributes of a header button drawn outside `overlay/1`: it says
  whether the overlay `name` is open, and sends `open` or `close` to the
  component with the DOM id `target` for the state it was drawn in.
  """
  def toggle_attrs(name, open, target) do
    %{
      "aria-haspopup" => "dialog",
      "aria-expanded" => to_string(open),
      "aria-controls" => open && "#{name}-panel",
      "phx-click" => JS.push(if(open, do: "close", else: "open"), target: target)
    }
  end

  attr :name, :string, required: true, doc: "the start of every DOM id, such as workspaces"
  attr :open, :boolean, required: true
  attr :target, :any, required: true, doc: "the LiveComponent (@myself) that takes the events"
  attr :title, :string, required: true
  attr :icon, :string, required: true
  attr :close_label, :string, required: true
  attr :panel_class, :string, default: nil, doc: "a class of the overlay's own on the panel"

  attr :toggle, :boolean,
    default: true,
    doc:
      "false when the header's button is drawn elsewhere (the schedules overlay's is the " <>
        "next-schedule button, with its countdown); see toggle_attrs/3"

  attr :anchor, :string,
    default: nil,
    doc: "the id of the header's button the focus goes back to, `<name>-toggle` by default"

  attr :back, :string,
    default: nil,
    doc:
      "while a detail view is shown, the back button's label (\"Back to the list\"); " <>
        "nil shows no back button"

  attr :back_focus, :string,
    default: nil,
    doc: "the id of what gets the focus after going back, such as the row that was opened"

  attr :status, :any,
    default: :none,
    doc:
      "what an action did, `{:info | :error, text}` or nil, set with say/3; " <>
        "leave it out for an overlay with no status line"

  slot :summary, required: true, doc: "the line under the title, which describes the dialog"
  slot :tools, doc: "the overlay's own buttons, before the close button"
  slot :head, doc: "what stays in the fixed header under the title, such as a search field"
  slot :inner_block, required: true, doc: "the body, which scrolls"

  def overlay(assigns) do
    assigns = assign(assigns, :anchor, assigns.anchor || "#{assigns.name}-toggle")

    ~H"""
    <button
      :if={@toggle}
      type="button"
      id={"#{@name}-toggle"}
      title={@title}
      aria-label={@title}
      aria-haspopup="dialog"
      aria-expanded={to_string(@open)}
      aria-controls={@open && "#{@name}-panel"}
      phx-click={JS.push(if(@open, do: "close", else: "open"), target: @target)}
      class={[
        "glass-btn glass-btn-quiet glass-btn-icon hidden sm:inline-flex",
        @open && "widgets-open"
      ]}
    >
      <.icon name={@icon} class="size-5" />
    </button>

    <.portal id={"#{@name}-portal"} target="body">
      <div :if={@open} id={"#{@name}-layer"}>
        <div id={"#{@name}-scrim"} class="widgets-scrim glass-scrim" aria-hidden="true"></div>
        <section
          id={"#{@name}-panel"}
          role="dialog"
          aria-labelledby={"#{@name}-title"}
          aria-describedby={"#{@name}-summary"}
          phx-hook="OverlayPanel"
          data-title={"#{@name}-title"}
          data-anchor={@anchor}
          data-fallback="nav-menu"
          data-close-button={"#{@name}-close"}
          data-portal={"#{@name}-portal"}
          phx-click-away={close(@target)}
          class={["widgets-panel overlay-panel glass glass-sheet", @panel_class]}
        >
          <header id={"#{@name}-head"} class="widgets-head">
            <div class="widgets-grip" aria-hidden="true"></div>
            <div class="flex items-center gap-3">
              <button
                :if={@back}
                type="button"
                id={"#{@name}-back"}
                aria-label={@back}
                title={@back}
                phx-hook="OverlayBack"
                data-panel={"#{@name}-panel"}
                data-return={@back_focus}
                phx-click={JS.push("back", value: %{from: @back}, target: @target)}
                class="glass-btn glass-btn-quiet glass-btn-icon -ml-1 shrink-0"
              >
                <.icon name="hero-arrow-left" class="size-5" />
              </button>
              <span
                :if={!@back}
                class="grid size-10 shrink-0 place-items-center rounded-xl bg-fill"
              >
                <.icon name={@icon} class="size-5" />
              </span>
              <div class="min-w-0 flex-1">
                <h2
                  id={"#{@name}-title"}
                  tabindex="-1"
                  class="text-lg font-bold tracking-tight focus:outline-none"
                >
                  {@title}
                </h2>
                <p id={"#{@name}-summary"} class="text-xs text-ink-muted">
                  {render_slot(@summary)}
                </p>
              </div>
              {render_slot(@tools)}
              <button
                type="button"
                id={"#{@name}-close"}
                aria-label={@close_label}
                title="Close"
                phx-click={close(@target)}
                class="glass-btn glass-btn-quiet glass-btn-icon"
              >
                <.icon name="hero-x-mark" class="size-5" />
              </button>
            </div>
            <p
              :if={@status != :none}
              id={"#{@name}-status"}
              role="status"
              data-tone={match?({:error, _}, @status) && "error"}
              class={
                [
                  # Whitespace is left in an empty line, so :empty would not
                  # match; the margin comes only with something to say.
                  "text-xs",
                  @status && "mt-2",
                  if(match?({:error, _}, @status), do: "text-error", else: "text-ink-muted")
                ]
              }
            >
              {status_text(@status)}
            </p>
            {render_slot(@head)}
          </header>

          <div id={"#{@name}-body"} class="widgets-body">
            {render_slot(@inner_block)}
          </div>
        </section>
      </div>
    </.portal>
    """
  end

  # The event reaches the panel's hook, which hides the panel at once, on a
  # page that has lost its connection too, where the push goes nowhere.
  defp close(target),
    do: "joseph:overlay-closing" |> JS.dispatch() |> JS.push("close", target: target)

  defp status_text({_kind, text}), do: text
  defp status_text(_none), do: nil
end
