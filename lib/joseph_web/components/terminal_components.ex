defmodule JosephWeb.TerminalComponents do
  @moduledoc """
  The row of keys under a task's terminal on a touch screen.

  An on-screen keyboard has no arrows, Esc, Tab or Ctrl, and an agent's
  menu is answered with them. The row is in the page on every device and
  `assets/css/app.css` shows it only where the main pointer is a finger.
  `assets/js/terminal_keys.js` runs it.
  """
  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  # {key, name for a screen reader, what it shows, when it shows}. An entry
  # with "plain" gives its place to one with "ctrl" while Ctrl is on.
  @before_ctrl [
    {"esc", "Escape", "Esc", nil},
    {"tab", "Tab", "Tab", "plain"},
    {"shift-tab", "Shift+Tab", "Shift Tab", "ctrl"}
  ]
  @after_ctrl [
    {"left", "Left arrow", "hero-arrow-left", "plain"},
    {"up", "Up arrow", "hero-arrow-up", "plain"},
    {"down", "Down arrow", "hero-arrow-down", "plain"},
    {"right", "Right arrow", "hero-arrow-right", "plain"},
    {"enter", "Enter", "hero-arrow-turn-down-left", "plain"},
    {"ctrl-c", "Ctrl+C", "^C", "ctrl"},
    {"ctrl-d", "Ctrl+D", "^D", "ctrl"},
    {"ctrl-o", "Ctrl+O", "^O", "ctrl"},
    {"ctrl-t", "Ctrl+T", "^T", "ctrl"},
    {"ctrl-x", "Ctrl+X", "^X", "ctrl"}
  ]
  @repeats ~w(left up down right)

  @doc "The row. It belongs inside the element the `Terminal` hook is on."
  def terminal_keys(assigns) do
    assigns = assign(assigns, before_ctrl: @before_ctrl, after_ctrl: @after_ctrl)

    ~H"""
    <div
      id="terminal-keys"
      data-terminal-keys
      role="group"
      aria-label="Terminal keys"
      class="terminal-keys"
    >
      <.key :for={key <- @before_ctrl} key={key} />
      <button
        type="button"
        id="terminal-key-ctrl"
        data-terminal-ctrl
        aria-pressed="false"
        aria-disabled="true"
        aria-label="Control, for the next key"
        class="glass-btn terminal-key"
      >
        Ctrl
      </button>
      <.key :for={key <- @after_ctrl} key={key} />
    </div>
    """
  end

  attr :key, :any, required: true

  defp key(%{key: {name, label, shows, shown_when}} = assigns) do
    assigns =
      assign(assigns,
        name: name,
        label: label,
        shows: shows,
        shown_when: shown_when,
        repeats?: name in @repeats
      )

    ~H"""
    <button
      type="button"
      id={"terminal-key-#{@name}"}
      data-terminal-key={@name}
      data-terminal-when={@shown_when}
      data-terminal-repeat={@repeats?}
      aria-label={@label}
      aria-disabled="true"
      hidden={@shown_when == "ctrl"}
      class="glass-btn terminal-key"
    >
      <.icon :if={String.starts_with?(@shows, "hero-")} name={@shows} class="size-5" />
      <span
        :if={not String.starts_with?(@shows, "hero-")}
        aria-hidden="true"
        class={@name == "shift-tab" && "text-[0.6875rem]"}
      >{@shows}</span>
    </button>
    """
  end
end
