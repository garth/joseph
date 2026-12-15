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
  it closes it.

  The `OverlayPanel` hook (`assets/js/overlay.js`) moves the focus to the
  title when the overlay opens and back to the header button when it
  closes, or, on a phone, where that button is hidden and the menu opened
  the overlay, to the menu button.

  Every id is the overlay's `name` and a suffix: `<name>-toggle`,
  `<name>-portal`, `<name>-layer`, `<name>-scrim`, `<name>-panel`,
  `<name>-head`, `<name>-title`, `<name>-summary`, `<name>-close` and
  `<name>-body`.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS

  @doc """
  The attributes of the component's root: Esc sends `close` to `target`
  while the overlay is open, and nothing listens while it is closed.
  """
  def root_attrs(open, target) do
    %{
      "phx-window-keydown" => open && JS.push("close", target: target),
      "phx-key" => open && "Escape"
    }
  end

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
          phx-click-away={JS.push("close", target: @target)}
          class={["widgets-panel overlay-panel glass glass-sheet", @panel_class]}
        >
          <header id={"#{@name}-head"} class="widgets-head">
            <div class="widgets-grip" aria-hidden="true"></div>
            <div class="flex items-center gap-3">
              <span class="grid size-10 shrink-0 place-items-center rounded-xl bg-fill">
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
                phx-click={JS.push("close", target: @target)}
                class="glass-btn glass-btn-quiet glass-btn-icon"
              >
                <.icon name="hero-x-mark" class="size-5" />
              </button>
            </div>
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
end
