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
  alias Joseph.Replies
  alias JosephWeb.AttachmentUploads
  alias Phoenix.LiveView.JS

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
        reaction: reaction(reactions, event),
        # The message of Joseph's it replies to, if any.
        reply_to: Replies.of(event)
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
      reaction: reaction(reactions, event),
      closed: closed(event, reactions),
      decision: decision(event, reactions)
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

  defp closed_label("replied"), do: "Answered with a reply"
  defp closed_label("withdrawn"), do: "Withdrawn by Joseph"
  defp closed_label("replaced"), do: "Asked again"
  defp closed_label("settled"), do: "Closed by Joseph"
  defp closed_label("lapsed"), do: "Lapsed"
  defp closed_label("changed"), do: "Closed because the pull request changed"
  defp closed_label(_task), do: "Closed when its task moved on"

  # How a question was settled with none of its buttons: with a reply, or
  # with no answer. Only a message with buttons and no choice is looked up.
  defp closed(event, reactions) do
    if Reactions.offered(event) != [] and reaction(reactions, event) == nil,
      do: Joseph.Needs.closed(event.session_id, event.seq)
  end

  # The reference its buttons answer with, while it can be answered.
  defp decision(event, reactions) do
    if Reactions.offered(event) != [] and reaction(reactions, event) == nil,
      do: Joseph.Needs.reference(event.session_id, event.seq)
  end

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

  `reply` puts a Reply button on a message of Joseph's, which sends the
  `reply` event with its seq and puts the focus in the message box. A
  message of the user's that replies to one of Joseph's (`reply_to`)
  begins with a line that quotes it and leads to it: in the page when it
  is there, otherwise to it on the History page of `conversation`.
  """
  attr :id, :string, required: true
  attr :message, :map, required: true
  attr :readonly, :boolean, default: false
  attr :reply, :boolean, default: false
  attr :conversation, :integer, default: nil

  def bubble(assigns) do
    assigns =
      assigns
      |> assign(:colour, Joseph.Topics.colour(Map.get(assigns.message, :topics, [])))
      |> assign(:labels, Map.get(assigns.message, :labels, []))
      |> assign(:reply_to, Map.get(assigns.message, :reply_to))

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
        "group/message max-w-[90%] rounded-[1.25rem] py-2 text-sm leading-relaxed sm:max-w-[min(85%,42rem)]",
        @message.who == :user &&
          [
            "glass-accent-fill rounded-br-md pr-3.5",
            if(@colour, do: "topic-bar topic-bar-on-accent pl-4.5", else: "pl-3.5")
          ],
        @message.who == :joseph &&
          "topic-bar topic-bar-end rounded-bl-md bg-solid pl-3.5 pr-4.5 text-ink ring-1 ring-inset ring-rim inset-shadow-[0_1px_0_var(--glass-edge-hi)] shadow-[0_4px_14px_-6px_var(--glass-shadow-colour)]"
      ]}
    >
      <.reply_quote
        :if={@reply_to}
        id={"#{@id}-reply-to"}
        reply={@reply_to}
        conversation={@conversation}
      />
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
        closed={@message[:closed] != nil}
        decision={@message[:decision]}
      />
      <p :if={@message[:closed]} id={"#{@id}-closed"} class="mt-1.5 text-xs text-ink-muted">
        {closed_label(@message.closed.settled_how)}
        <.clock id={"#{@id}-closed-at"} at={@message.closed.settled_at} /><span :if={
          @message.closed.settled_how == "lapsed"
        }>, then {@message.closed.default}</span>
      </p>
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
      <div class="mt-1 flex items-center gap-1.5">
        <.clock
          id={"#{@id}-at"}
          at={@message.at}
          class={[
            "block text-[10px]",
            if(@message.who == :user, do: "opacity-85", else: "text-ink-muted")
          ]}
        />
        <%!-- Reply: on a screen with a mouse it shows while the pointer
        is over the message or the focus is on it, and on a touch screen
        it is always there, with a larger target that takes no more room. --%>
        <button
          :if={@reply and @message.who == :joseph}
          type="button"
          id={"#{@id}-reply"}
          phx-click={JS.push("reply", value: %{seq: @message.id}) |> JS.focus(to: "#message-body")}
          aria-label="Reply"
          title="Reply"
          class={[
            "-my-1 grid size-6 shrink-0 cursor-pointer place-items-center rounded-full text-ink-muted",
            "transition hover:bg-fill hover:text-ink active:scale-[0.95] motion-reduce:transition-none",
            "focus-visible:opacity-100 focus-visible:outline-2 focus-visible:outline-primary",
            "[@media(hover:hover)]:opacity-0 group-hover/message:opacity-100 group-focus-within/message:opacity-100",
            "pointer-coarse:-my-2.5 pointer-coarse:size-10"
          ]}
        >
          <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" />
        </button>
      </div>
      <.reaction
        :if={@message.who == :user && @message.reaction}
        id={"#{@id}-reaction"}
        emoji={@message.reaction}
      />
    </div>
    """
  end

  @doc """
  The line at the top of a reply that quotes the message of Joseph's it
  answers. It is a link to that message on the History page, and
  `assets/js/reply.js` scrolls to the message instead when the page shows
  it. A reply to a question of an earlier conversation is only the link.
  """
  attr :id, :string, required: true
  attr :reply, :map, required: true
  attr :conversation, :integer, default: nil

  def reply_quote(assigns) do
    ~H"""
    <a
      id={@id}
      href={reply_href(@reply[:conversation] || @conversation, @reply.message)}
      data-reply-to={!@reply[:conversation] && "messages-#{@reply.message}"}
      class={[
        "mb-1 flex min-w-0 items-center gap-1 rounded-md text-[11px] font-medium leading-4 opacity-85",
        "hover:underline hover:opacity-100 focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-current"
      ]}
    >
      <.icon name="hero-arrow-turn-down-right-micro" class="size-3.5 shrink-0" />
      <span class="min-w-0 truncate">
        in reply to <q>{Replies.snippet(@reply.quote)}</q>
      </span>
    </a>
    """
  end

  defp reply_href(nil, seq), do: "#messages-#{seq}"
  defp reply_href(conversation, seq), do: "/history/#{conversation}?at=#{seq}"
end
