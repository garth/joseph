defmodule JosephWeb.ReactionComponents do
  @moduledoc """
  Emoji reactions in the conversation with Joseph (`Joseph.Reactions`):
  the mark Joseph leaves on a message from the user, and the choices
  Joseph offers under a message of its own.

  An emoji is drawn in the device's own emoji font (the `emoji` class in
  `assets/css/app.css`).
  """

  use Phoenix.Component

  @doc """
  Joseph's reaction to a message from the user: a small chip that hangs
  from the lower edge of the message's bubble, as in a chat app. It
  overlaps the bubble by no more than the bubble's padding, so it covers
  none of the text. The bubble has to be `relative` and to leave room
  below itself.
  """
  attr :id, :string, required: true
  attr :emoji, :string, required: true

  def reaction(assigns) do
    ~H"""
    <span
      id={@id}
      title={"Joseph reacted with #{@emoji}"}
      class="reaction-chip absolute -bottom-5 left-3 inline-flex h-7 min-w-9 items-center justify-center rounded-full bg-base-100 px-2 text-base leading-none text-base-content shadow-sm ring-1 ring-base-300"
    >
      <span class="sr-only">Joseph reacted with</span>
      <span class="emoji">{@emoji}</span>
    </span>
    """
  end

  @doc """
  The emoji Joseph offers as answers to one of its messages, as buttons.
  `message` is the number of the message's event and `options` a list of
  maps with `:emoji` and `:label`. A button sends `react` with the message
  and the emoji.

  The user chooses once. After that `chosen` is the emoji they chose: its
  button is marked as pressed, the others are greyed, none can be pressed,
  and a line for screen readers says what the answer was.
  """
  attr :id, :string, required: true
  attr :message, :integer, required: true
  attr :options, :list, required: true
  attr :chosen, :string, default: nil

  def reaction_options(assigns) do
    ~H"""
    <div
      id={@id}
      role="group"
      aria-label={if(@chosen, do: "Your answer", else: "Answer with a reaction")}
      class="mt-2 flex flex-wrap items-center gap-2"
    >
      <button
        :for={{option, index} <- Enum.with_index(@options)}
        type="button"
        id={"#{@id}-#{index}"}
        phx-click="react"
        phx-value-message={@message}
        phx-value-emoji={option.emoji}
        disabled={@chosen != nil}
        aria-pressed={to_string(@chosen == option.emoji)}
        aria-label={name(option)}
        title={option.label || "Answer with #{option.emoji}"}
        class={[
          "inline-flex h-11 min-w-14 cursor-pointer items-center justify-center rounded-full px-3",
          "text-xl leading-none ring-1 transition duration-150 motion-reduce:transition-none",
          "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary",
          "disabled:cursor-default",
          @chosen == nil &&
            "bg-base-100 ring-base-300 hover:-translate-y-px hover:ring-primary/60 hover:shadow-sm active:scale-95 phx-click-loading:opacity-60",
          @chosen == option.emoji && "bg-primary/15 ring-2 ring-primary",
          @chosen not in [nil, option.emoji] && "bg-base-100 opacity-40 grayscale ring-base-300"
        ]}
      >
        <span class="emoji">{option.emoji}</span>
      </button>
      <span :if={@chosen} id={"#{@id}-answer"} role="status" class="sr-only">
        You answered {answer(@options, @chosen)}.
      </span>
    </div>
    """
  end

  # A button's name for a screen reader, which reads an emoji by its name:
  # the emoji, and what Joseph said it means.
  defp name(%{emoji: emoji, label: nil}), do: emoji
  defp name(%{emoji: emoji, label: label}), do: "#{emoji} #{label}"

  defp answer(options, chosen) do
    case Enum.find(options, &(&1.emoji == chosen)) do
      nil -> chosen
      option -> name(option)
    end
  end
end
