defmodule JosephWeb.ReactionComponents do
  @moduledoc """
  Emoji reactions in the conversation with Joseph (`Joseph.Reactions`):
  the mark Joseph leaves on the top left corner of a message from the
  user, and the choices Joseph offers on the bottom right corner of a
  message of its own.

  An emoji is drawn in the device's own emoji font (the `emoji` class in
  `assets/css/app.css`).
  """

  use Phoenix.Component

  @doc """
  The room a message's bubble has to leave for its reactions, as classes
  for the bubble. Both kinds of reaction are placed on the bubble's edge
  (`reaction/1` and `reaction_options/1`), so the bubble has to be
  `relative`, and it keeps clear of the message above or below.

  A message from the user with Joseph's reaction leaves room above itself
  for the chip on its top left corner. A message from Joseph with options
  leaves room below itself for the row on its bottom right corner, more
  padding at the bottom so that the row covers no text, and a minimum
  width so that a short message still holds the whole row clear of its
  left edge.
  """
  def bubble_room(%{who: :user, reaction: reaction}) when is_binary(reaction), do: "relative mt-4"

  def bubble_room(%{who: :joseph, options: [_ | _] = options}),
    do: ["relative mb-6 pb-4", min_width(length(options))]

  def bubble_room(_message), do: nil

  # A button is 44 pixels wide with 4 between buttons, the row is 8 pixels
  # in from the bubble's right edge, and it keeps 12 clear of the left edge
  # and its project colour. The classes are written out whole for Tailwind.
  defp min_width(1), do: "min-w-16"
  defp min_width(2), do: "min-w-28"
  defp min_width(3), do: "min-w-40"
  defp min_width(_), do: "min-w-52"

  @doc """
  Joseph's reaction to a message from the user: a chip on the top left
  corner of the message's bubble, as in a chat app. It covers the corner,
  not the text, and pops into place when it arrives. The bubble needs the
  room `bubble_room/1` gives it.

  The chip's look (`reaction-chip` in `assets/css/app.css`) reads against
  both the bubble and the panel behind it: a fill tinted with the theme's
  primary colour, an edge in the primary colour, and a ring of the
  panel's colour round that.
  """
  attr :id, :string, required: true
  attr :emoji, :string, required: true

  def reaction(assigns) do
    ~H"""
    <span
      id={@id}
      title={"Joseph reacted with #{@emoji}"}
      class="reaction-chip reaction-in absolute -top-4 -left-4 inline-flex h-7 min-w-7 items-center justify-center rounded-full px-1 text-base leading-none text-base-content"
    >
      <span class="sr-only">Joseph reacted with</span>
      <span class="emoji">{@emoji}</span>
    </span>
    """
  end

  @doc """
  The emoji Joseph offers as answers to one of its messages, as buttons in
  a row on the bottom right corner of the message's bubble, which needs
  the room `bubble_room/1` gives it. `message` is the number of the
  message's event and `options` a list of maps with `:emoji` and `:label`.
  A button sends `react` with the message and the emoji.

  Each button is a 44 pixel square to tap, round a smaller chip drawn like
  Joseph's own reaction (`reaction-chip`). The user chooses once. After
  that `chosen` is the emoji they chose: its button is marked as pressed
  and filled, the others are greyed, none can be pressed, and a line for
  screen readers says what the answer was.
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
      class="absolute right-2 -bottom-[26px] flex items-center gap-1"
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
        data-state={state(@chosen, option.emoji)}
        class="reaction-option group inline-flex size-11 cursor-pointer items-center justify-center rounded-full outline-none disabled:cursor-default phx-click-loading:opacity-60"
      >
        <span class="reaction-chip inline-flex h-8 min-w-10 items-center justify-center rounded-full px-2 text-lg leading-none transition duration-150 motion-reduce:transition-none">
          <span class="emoji">{option.emoji}</span>
        </span>
      </button>
      <span :if={@chosen} id={"#{@id}-answer"} role="status" class="sr-only">
        You answered {answer(@options, @chosen)}.
      </span>
    </div>
    """
  end

  defp state(nil, _emoji), do: "open"
  defp state(chosen, chosen), do: "chosen"
  defp state(_chosen, _emoji), do: "off"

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
