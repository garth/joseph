defmodule JosephWeb.ConversationComponents do
  @moduledoc """
  A message of the conversation with Joseph, as the dashboard shows the
  conversation in use and the History page an earlier one: what the event
  says (`message/2`) and how it is drawn (`bubble/1`).
  """

  use Phoenix.Component

  import JosephWeb.AttachmentComponents
  import JosephWeb.CoreComponents, only: [icon: 1]
  import JosephWeb.JosephComponents
  import JosephWeb.ReactionComponents

  alias Joseph.Reactions
  alias JosephWeb.AttachmentUploads

  @doc """
  The parts of Joseph's log that are the conversation: what the user sent
  and what Joseph said to the user, as a map for `bubble/1`, or `nil` for
  any other event. `reactions` has the emoji each message was answered
  with, by the number of its event (`Joseph.Reactions.of/1`): Joseph's
  reaction to a message from the user, and the user's choice among the
  options a message from Joseph offers. A reaction the user chose is an
  input too, and is shown on the message it answers and not as a message.
  """
  def message(%{type: "input_queued", sender: "user"} = event, reactions) do
    if Reactions.reaction?(event) do
      nil
    else
      %{
        id: event.seq,
        who: :user,
        # What the user wrote. The body is what Joseph was given, which has
        # the list of attachments after it.
        text: event.payload["text"] || event.payload[:text] || payload(event, "body"),
        attachments: AttachmentUploads.views(event),
        at: event.inserted_at,
        tasks: [],
        options: [],
        reaction: reaction(reactions, event)
      }
    end
  end

  def message(%{type: "user_notified"} = event, reactions),
    do: %{
      id: event.seq,
      who: :joseph,
      text: payload(event, "message"),
      attachments: [],
      at: event.inserted_at,
      tasks: strings(event, "tasks"),
      options: Reactions.offered(event),
      reaction: reaction(reactions, event)
    }

  # Where Joseph's harness compacted the conversation, or a compaction
  # that did not happen (issue #48): a line across the conversation, not a
  # message from anyone. Only the compaction of pull request #91 writes
  # these events, and the dashboard's wording there is kept.
  def message(%{type: "compacted"} = event, _reactions) do
    text =
      if payload(event, "trigger") == "auto",
        do: "Joseph's harness compacted the conversation",
        else: "Conversation compacted"

    marker(event, :compacted, text)
  end

  def message(%{type: "compact_failed"} = event, _reactions) do
    text =
      case {payload(event, "reason"), payload(event, "message")} do
        {"timeout", _} -> "Compacting took too long and was given up"
        {"interrupted", _} -> "Compacting was interrupted"
        {"not_started", _} -> "Joseph's harness did not start compacting"
        {"busy", _} -> "Joseph stayed busy too long, so the conversation was not compacted"
        {_reason, ""} -> "The conversation was not compacted"
        {_reason, message} -> "The conversation was not compacted: #{message}"
      end

    marker(event, :compact_failed, text)
  end

  def message(_event, _reactions), do: nil

  defp marker(event, kind, text) do
    %{
      id: event.seq,
      who: :marker,
      kind: kind,
      text: text,
      attachments: [],
      at: event.inserted_at,
      tasks: [],
      options: [],
      reaction: nil
    }
  end

  @doc "The messages among `events`, in order, with their reactions."
  def messages(events) do
    reactions = Reactions.of(events)
    for event <- events, message = message(event, reactions), do: message
  end

  defp reaction(reactions, event), do: get_in(reactions, [event.seq, :emoji])

  # The tasks a message from Joseph is about. A message from
  # before messages carried them has none.
  defp strings(event, key) do
    case field(event.payload, key) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  defp payload(event, key), do: field(event.payload, key) || ""

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written. The key is not made an atom: one
  # that no loaded module has named yet would raise.
  defp field(payload, key) do
    Map.get(payload, key) ||
      Enum.find_value(payload, fn
        {name, value} when is_atom(name) -> if Atom.to_string(name) == key, do: value
        _other -> nil
      end)
  end

  @doc """
  A marker, a line across the conversation: where it was compacted, or a
  compaction that did not happen. The messages above it stay, since they
  come from the log and not from Joseph's context.
  """
  attr :id, :string, required: true
  attr :message, :map, required: true

  def marker(assigns) do
    ~H"""
    <p
      id={"#{@id}-marker"}
      data-marker={@message.kind}
      class="glass-chip flex max-w-[90%] items-center gap-1.5 rounded-full px-3 py-1 text-[11px] text-ink-muted"
    >
      <.icon
        :if={@message.kind == :compacted}
        name="hero-arrows-pointing-in-micro"
        class="size-3.5 shrink-0"
      />
      <.icon
        :if={@message.kind == :compact_failed}
        name="hero-exclamation-triangle-micro"
        class="size-3.5 shrink-0 text-warning"
      />
      <span>{@message.text}</span>
      <.clock id={"#{@id}-at"} at={@message.at} class="shrink-0" />
    </p>
    """
  end

  @doc """
  One message: the user's on the right in the accent, Joseph's on the left
  with its topic's colour on its right edge. `message` may have `topics`,
  each with `name` and `colour` (`Joseph.Topics.of_messages/2`), and
  `labels`, the topics named above a message of Joseph's. `readonly` draws
  the answers a message offered without letting them be chosen, for a
  conversation that has ended.
  """
  attr :id, :string, required: true
  attr :message, :map, required: true
  attr :readonly, :boolean, default: false

  def bubble(assigns) do
    assigns =
      assigns
      |> assign(:colour, Joseph.Topics.colour(Map.get(assigns.message, :topics, [])))
      |> assign(:labels, Map.get(assigns.message, :labels, []))

    ~H"""
    <%!-- A message has an edge in the colour of its first topic, as wide
    as a task card's: Joseph's on its right, with the topics' names above
    the text, and the user's on its left. A message filed under nothing
    but General has the neutral grey on Joseph's and no edge on the
    user's. Joseph's four corners are alike. It is glass with a firm tint
    and no blur, so that its text holds over the brightest and the darkest
    parts of the picture and a long conversation costs the browser no more
    than a short one. An outline and a lit top edge mark where it ends. The
    user's own message is in the accent. On a phone a message may take nine
    tenths of the screen's width. --%>
    <div
      data-colour={@colour}
      style={topic_bar_style(@colour)}
      class={[
        bubble_room(@message),
        "max-w-[90%] rounded-[1.25rem] py-2 text-sm leading-relaxed sm:max-w-[min(85%,42rem)]",
        @message.who == :user &&
          [
            "glass-accent-fill rounded-br-md pr-3.5",
            if(@colour, do: "topic-bar topic-bar-on-accent pl-4.5", else: "pl-3.5")
          ],
        @message.who == :joseph &&
          "topic-bar topic-bar-end rounded-bl-md bg-solid pl-3.5 pr-4.5 text-ink ring-1 ring-inset ring-rim inset-shadow-[0_1px_0_var(--glass-edge-hi)] shadow-[0_4px_14px_-6px_var(--glass-shadow-colour)]"
      ]}
    >
      <p
        :if={@message.who == :joseph and @labels != []}
        id={"#{@id}-topics"}
        class="mb-1 flex flex-wrap items-center gap-x-2.5 text-[11px] font-semibold leading-4 text-ink-muted"
      >
        <.topic_tag :for={topic <- @labels} topic={topic} />
      </p>
      <.message_attachments
        :if={@message.attachments != []}
        id={"#{@id}-attachments"}
        attachments={@message.attachments}
      />
      <%!-- The text stays on one line with its tags: the paragraph keeps
      white space, so a line break here would show as padding. A message
      may be attachments alone. --%>
      <p
        :if={@message.who == :user and @message.text != ""}
        class="whitespace-pre-wrap break-words"
        phx-no-format
      >{@message.text}</p>
      <div :if={@message.who == :joseph} class="markdown break-words">
        {JosephWeb.Markdown.to_html(@message.text)}
      </div>
      <%!-- The answers Joseph offers to this message, on its bottom right
      corner, and on the top left corner of the user's own message the
      emoji Joseph answered it with. --%>
      <.reaction_options
        :if={@message.options != []}
        id={"#{@id}-reactions"}
        message={@message.id}
        options={@message.options}
        chosen={@message.reaction}
        readonly={@readonly}
      />
      <%!-- Under a topic, a message shown there that is filed under other
      topics says which: the answer to a message sent in the view, which
      Joseph filed elsewhere. --%>
      <p
        :if={Map.get(@message, :elsewhere, []) != []}
        id={"#{@id}-elsewhere"}
        class={[
          "mt-1.5 flex items-center gap-1 text-[11px] font-medium",
          if(@message.who == :user, do: "opacity-85", else: "text-ink-muted")
        ]}
      >
        <.icon name="hero-funnel-micro" class="size-3.5 shrink-0" />
        <span>Filed under {Enum.join(@message.elsewhere, ", ")}</span>
      </p>
      <.clock
        id={"#{@id}-at"}
        at={@message.at}
        class={[
          "mt-1 block text-[10px]",
          if(@message.who == :user, do: "opacity-85", else: "text-ink-muted")
        ]}
      />
      <.reaction
        :if={@message.who == :user && @message.reaction}
        id={"#{@id}-reaction"}
        emoji={@message.reaction}
      />
    </div>
    """
  end
end
