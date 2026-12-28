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
  left edge. Options with labels sit inside the bubble, under the text,
  so they need no room outside it.
  """
  def bubble_room(%{who: :user, reaction: reaction}) when is_binary(reaction), do: "relative mt-4"

  def bubble_room(%{who: :joseph, options: [_ | _] = options}) do
    if labelled?(options),
      do: nil,
      else: ["relative mb-6 pb-4", min_width(length(options))]
  end

  def bubble_room(_message), do: nil

  # A button is 44 pixels wide with 4 between buttons, the row is 8 pixels
  # in from the bubble's right edge, and it keeps 12 clear of the left edge
  # and its topic colour. The classes are written out whole for Tailwind.
  defp min_width(1), do: "min-w-16"
  defp min_width(2), do: "min-w-28"
  defp min_width(3), do: "min-w-40"
  defp min_width(_), do: "min-w-52"

  @doc """
  Joseph's reaction to a message from the user: a chip on the top left
  corner of the message's bubble, as in a chat app. It covers the corner,
  not the text, and pops into place when it arrives. The bubble needs the
  room `bubble_room/1` gives it.

  The chip (`reaction-chip` in `assets/css/app.css`) is a solid pill of
  glass fill tinted with the accent, with a lit top edge, lifted off the
  bubble and the page by a soft shadow.
  """
  attr :id, :string, required: true
  attr :emoji, :string, required: true

  def reaction(assigns) do
    ~H"""
    <span
      id={@id}
      title={"Joseph reacted with #{@emoji}"}
      class="reaction-chip reaction-in absolute -top-4 -left-4 inline-flex h-6.5 min-w-6.5 items-center justify-center rounded-full px-1.5 text-sm leading-none text-ink"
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

  When no option has a label, the buttons are in a row on the bottom right
  corner of the message's bubble, which needs the room `bubble_room/1`
  gives it. Each is a 44 pixel square to tap, round a smaller chip
  (`reaction-chip`) tinted with the primary colour, and its tooltip says
  what it does.

  When any option has a label, every label is shown beside its emoji,
  since a touch screen has no tooltips. The buttons then sit inside the
  bubble under the text and wrap onto as many lines as they need; a label
  wraps too rather than being cut. A button is 44 pixels high on a touch
  screen. Its name for a screen reader is the emoji and the label, given
  once in `aria-label`.

  The user chooses once. After that `chosen` is the emoji they chose: its
  button is marked as pressed and filled with the primary colour, the
  others go flat and grey, none can be pressed, and a line for screen
  readers says what the answer was.

  `readonly` shows the options of a conversation that has ended (the
  History page): none can be pressed, whether or not one was chosen.
  `closed` is for a question that was settled without one of them: none
  can be pressed, and all are flat and grey.

  A row of the "Needs you" list (`JosephWeb.NeedsComponents`) shows the
  same buttons. It has no bubble with a corner, so it asks for the layout
  under the text whatever the options (`labelled`), and it names the
  conversation the message is in (`session`), which `react` is sent with.

  `decision` is the reference of the question as it was drawn
  (`Joseph.Needs.Decision`), which `react` is sent with as well, so that a
  page that still shows the question as it was before cannot answer it.
  """
  attr :id, :string, required: true
  attr :message, :integer, required: true
  attr :options, :list, required: true
  attr :chosen, :string, default: nil
  attr :readonly, :boolean, default: false
  attr :closed, :boolean, default: false
  attr :session, :string, default: nil
  attr :labelled, :boolean, default: false
  attr :decision, :string, default: nil

  def reaction_options(assigns) do
    assigns =
      assigns
      |> assign(:labelled, assigns.labelled or labelled?(assigns.options))
      |> assign(:readonly, assigns.readonly or assigns.closed)

    ~H"""
    <div
      id={@id}
      role="group"
      aria-label={
        cond do
          @chosen -> "Your answer"
          @readonly -> "Answers offered"
          true -> "Answer with a reaction"
        end
      }
      data-labelled={to_string(@labelled)}
      class={
        if(@labelled,
          do: "mt-2 -mb-1 flex flex-wrap items-center gap-x-1.5",
          else: "absolute right-2 -bottom-[26px] flex items-center gap-1"
        )
      }
    >
      <button
        :for={{option, index} <- Enum.with_index(@options)}
        type="button"
        id={"#{@id}-#{index}"}
        phx-click={!@readonly && "react"}
        phx-value-message={@message}
        phx-value-session={@session}
        phx-value-decision={@decision}
        phx-value-emoji={option.emoji}
        disabled={@chosen != nil or @readonly}
        aria-pressed={to_string(@chosen == option.emoji)}
        aria-label={name(option)}
        title={if(!@labelled and !@readonly, do: "Answer with #{option.emoji}")}
        data-state={if(@closed, do: "off", else: state(@chosen, option.emoji))}
        class={[
          "reaction-option group inline-flex cursor-pointer items-center rounded-full outline-none disabled:cursor-default phx-click-loading:opacity-60",
          if(@labelled,
            do: "min-h-10 max-w-full text-left pointer-coarse:min-h-11",
            else: "size-11 justify-center"
          )
        ]}
      >
        <span
          :if={!@labelled}
          class="reaction-chip inline-flex h-7 min-w-9 items-center justify-center rounded-full px-2 text-base leading-none transition duration-150 motion-reduce:transition-none"
        >
          <span class="emoji">{option.emoji}</span>
        </span>
        <span
          :if={@labelled}
          class="reaction-chip inline-flex min-h-8 max-w-full items-center gap-1.5 rounded-2xl py-1 pr-3 pl-2.5 text-[13px] leading-[1.15rem] font-medium transition duration-150 motion-reduce:transition-none"
        >
          <span class="emoji text-base">{option.emoji}</span>
          <span
            :if={option.label}
            id={"#{@id}-#{index}-label"}
            class="reaction-label min-w-0 break-words"
          >
            {option.label}
          </span>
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

  # Whether any option has words of its own to show beside its emoji.
  defp labelled?(options), do: Enum.any?(options, &(&1.label != nil))

  defp answer(options, chosen) do
    case Enum.find(options, &(&1.emoji == chosen)) do
      nil -> chosen
      option -> name(option)
    end
  end
end
