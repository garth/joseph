defmodule JosephWeb.ConversationComponents do
  @moduledoc """
  A message of the conversation with Joseph, as the dashboard shows the
  conversation in use and the History page an earlier one: what the event
  says (`message/2`) and how it is drawn (`bubble/1`).
  """

  use Phoenix.Component

  import JosephWeb.AttachmentComponents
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
        projects: [],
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
      projects: strings(event, "projects"),
      tasks: strings(event, "tasks"),
      options: Reactions.offered(event),
      reaction: reaction(reactions, event)
    }

  def message(_event, _reactions), do: nil

  @doc "The messages among `events`, in order, with their reactions."
  def messages(events) do
    reactions = Reactions.of(events)
    for event <- events, message = message(event, reactions), do: message
  end

  defp reaction(reactions, event), do: get_in(reactions, [event.seq, :emoji])

  # The tasks or projects a message from Joseph is about. A message from
  # before messages carried them has none.
  defp strings(event, key) do
    case event.payload[key] || event.payload[String.to_existing_atom(key)] do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written.
  defp payload(event, key) do
    event.payload[key] || event.payload[String.to_existing_atom(key)] || ""
  end

  @doc """
  One message: the user's on the right in the accent, Joseph's on the left
  with its project's colour on its right edge. `readonly` draws the
  answers a message offered without letting them be chosen, for a
  conversation that has ended.
  """
  attr :id, :string, required: true
  attr :message, :map, required: true
  attr :readonly, :boolean, default: false

  def bubble(assigns) do
    ~H"""
    <%!-- A message from Joseph has its right edge in the colour of the
    project it is about, as wide as a task card's, and the project's name
    above it. Its four corners are alike. It is glass with a firm tint and
    no blur, so that its text holds over the brightest and the darkest
    parts of the picture and a long conversation costs the browser no more
    than a short one. An outline and a lit top edge mark where it ends. The
    user's own message is in the accent. On a phone a message may take nine
    tenths of the screen's width. --%>
    <div
      data-projects={@message.who == :joseph && Enum.join(@message.projects, " ")}
      style={project_bar_style(@message.projects)}
      class={[
        bubble_room(@message),
        "max-w-[90%] rounded-[1.25rem] py-2 text-sm leading-relaxed sm:max-w-[min(85%,42rem)]",
        @message.who == :user &&
          "glass-accent-fill rounded-br-md px-3.5",
        @message.who == :joseph &&
          "project-bar project-bar-end rounded-bl-md bg-solid pl-3.5 pr-4.5 text-ink ring-1 ring-inset ring-rim inset-shadow-[0_1px_0_var(--glass-edge-hi)] shadow-[0_4px_14px_-6px_var(--glass-shadow-colour)]"
      ]}
    >
      <p
        :if={@message.projects != []}
        id={"#{@id}-projects"}
        class="mb-1 flex flex-wrap items-center gap-x-2.5 text-[11px] font-semibold leading-4 text-ink-muted"
      >
        <.project :for={name <- @message.projects} name={name} />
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
