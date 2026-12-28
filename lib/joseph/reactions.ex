defmodule Joseph.Reactions do
  @moduledoc """
  Emoji reactions in the conversation between the user and Joseph, so
  that a short exchange can stay short.

  They go both ways.

  Joseph reacts to a message from the user with `react_to_user/2` (the
  tool of that name). The reaction is a `reacted_to_user` event in
  Joseph's log, whose payload holds the `emoji`, the number (`message`)
  of the `input_queued` event that is the user's message, and how that
  message began (`quote`), masked whole (`Joseph.Secrets`) before it is
  cut, so that what the tool gives back holds no part of a secret the
  whole message would have matched. Joseph is not shown numbers for the user's
  messages, so the reaction always goes on the latest message the user
  typed that Joseph has been given. A second reaction on the same message
  replaces the first.

  The user reacts to a message from Joseph with `choose/4`, and only with
  an emoji Joseph offered: `notify_user` takes a list of options
  (`options/1`), which the `user_notified` event keeps as `reactions`. The
  choice reaches Joseph as an input from the user, by the same path as a
  typed message. Its body is a JSON object of type `user_reaction`, and
  its `input_queued` event carries the choice as `reaction` (`emoji`,
  `label` and `message`, the number of the `user_notified` event). The
  input's idempotency key is made from that number, so a message is
  answered with a reaction once: the first choice stands, and a second is
  refused. The body quotes the opening of the stored message, and gives
  the option's label, both masked as the quote of a reply is
  (`Joseph.Replies`). For a question that stands for a pull request or a
  paused exchange, `decides` says which commit or pause the choice is about
  (`Joseph.Needs.decides/1`).

  Events are never changed, so what a message shows is worked out from the
  events after it: `of/1` for a whole log and `target/1` for one event.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Session}

  @max_options 4
  @max_label 40
  @quote_length 200

  @doc "The most options a message can offer."
  def max_options, do: @max_options

  ## Emoji

  @doc """
  Checks that `text` is one emoji and returns it without the white space
  around it. One emoji is one grapheme cluster, so an emoji with a skin
  tone, a flag, a keycap and a sequence held together by joiners each
  count as one. Letters, digits, words and two emoji in a row are
  `:error`.
  """
  def emoji(text) when is_binary(text) do
    text = String.trim(text)

    with true <- String.valid?(text),
         [cluster] <- String.graphemes(text),
         true <- emoji?(String.to_charlist(cluster)) do
      {:ok, cluster}
    else
      _ -> :error
    end
  end

  def emoji(_other), do: :error

  @variation 0xFE0F
  @joiner 0x200D
  @keycap 0x20E3

  # A keycap, such as 1️⃣.
  defp emoji?([base, @variation, @keycap]) when base in ~c"0123456789#*", do: true
  defp emoji?([base, @keycap]) when base in ~c"0123456789#*", do: true

  defp emoji?([first | rest] = points) do
    cond do
      # A flag is two regional indicators. One alone is a letter in a box.
      Enum.all?(points, &regional?/1) -> length(points) == 2
      pictograph?(first) -> Enum.all?(rest, &part?/1)
      true -> false
    end
  end

  defp regional?(point), do: point in 0x1F1E6..0x1F1FF

  # What may follow the first code point of an emoji: another pictograph
  # after a joiner, the selector that asks for the coloured form, a skin
  # tone (which is in the pictographs' range), or the tag characters that
  # spell out a flag such as Scotland's.
  defp part?(point) do
    point in [@variation, @joiner] or point in 0xE0020..0xE007F or pictograph?(point)
  end

  # The code points Unicode lists as emoji, by range. The symbols and
  # dingbats blocks and the planes of pictographs are taken whole.
  defp pictograph?(point) do
    point in [0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x2328, 0x23CF, 0x24C2] or
      point in [0x25B6, 0x25C0, 0x2B50, 0x2B55, 0x3030, 0x303D, 0x3297, 0x3299] or
      point in [0x1F004, 0x1F0CF] or
      point in 0x2194..0x2199 or
      point in 0x21A9..0x21AA or
      point in 0x231A..0x231B or
      point in 0x23E9..0x23F3 or
      point in 0x23F8..0x23FA or
      point in 0x25AA..0x25AB or
      point in 0x25FB..0x25FE or
      point in 0x2600..0x27BF or
      point in 0x2934..0x2935 or
      point in 0x2B05..0x2B07 or
      point in 0x2B1B..0x2B1C or
      point in 0x1F170..0x1F19A or
      point in 0x1F1E6..0x1F1FF or
      point in 0x1F200..0x1F251 or
      point in 0x1F300..0x1FAFF
  end

  ## The options Joseph offers

  @doc """
  Checks the options Joseph gave `notify_user` for the user to answer
  with. Each is an emoji, or a map with `emoji` and an optional `label`
  that says what it means. Returns `{:ok, options}`, each a map with
  `:emoji` and `:label`, or `{:error, message}` with words for Joseph.
  `nil` and an empty list are no options.
  """
  def options(nil), do: {:ok, []}
  def options([]), do: {:ok, []}

  def options(list) when is_list(list) and length(list) > @max_options do
    {:error,
     "reactions takes #{@max_options} options at most, and #{length(list)} were given. " <>
       "Nothing was sent. Offer fewer, or ask the question in words alone."}
  end

  def options(list) when is_list(list) do
    with {:ok, options} <- each_option(list, []) do
      emoji = Enum.map(options, & &1.emoji)

      if emoji == Enum.uniq(emoji) do
        {:ok, options}
      else
        {:error,
         "reactions offers the same emoji twice. Nothing was sent. Give each option an " <>
           "emoji of its own."}
      end
    end
  end

  def options(_other) do
    {:error,
     "reactions must be a list of options, each a single emoji or an object with emoji " <>
       "and label. Nothing was sent."}
  end

  defp each_option([], done), do: {:ok, Enum.reverse(done)}

  defp each_option([given | rest], done) do
    with {:ok, option} <- option(given), do: each_option(rest, [option | done])
  end

  defp option(%{"emoji" => given} = option), do: option(given, option["label"])
  defp option(given), do: option(given, nil)

  defp option(given, label) do
    with {:ok, emoji} <- emoji(given),
         {:ok, label} <- label(label) do
      {:ok, %{emoji: emoji, label: label}}
    else
      :error -> {:error, not_an_emoji("each option in reactions", given)}
      {:error, _message} = error -> error
    end
  end

  defp label(nil), do: {:ok, nil}

  defp label(label) when is_binary(label) do
    case label |> String.split() |> Enum.join(" ") do
      "" ->
        {:ok, nil}

      label ->
        if String.length(label) <= @max_label,
          do: {:ok, label},
          else:
            {:error,
             "the label #{inspect(label)} is too long: a label has #{@max_label} " <>
               "characters at most. Nothing was sent. Say what the option means in the " <>
               "message and keep the label to a word or two."}
    end
  end

  defp label(other) do
    {:error, "a label must be text, not #{inspect(other)}. Nothing was sent."}
  end

  defp not_an_emoji(what, given) do
    "#{what} must be a single emoji, such as 👍, and #{inspect(given)} is not one. " <>
      "Nothing was sent. Words go in a message, with notify_user."
  end

  ## Joseph reacts to the user

  @doc """
  Puts `emoji` on the latest message the user typed that Joseph's agent
  has been given, as a `reacted_to_user` event in Joseph's log. Returns
  `{:ok, event}`, or `{:error, message}` when `emoji` is not one emoji or
  there is no message to put it on.

  `topics` files the message under those topics, as Joseph's. Without
  it, a message that has no topic yet takes those of Joseph's latest
  message, or the default one (`Joseph.Topics.for_reaction/3`).
  """
  def react_to_user(%Session{kind: "coordinator"} = caller, emoji, topics \\ nil) do
    with {:emoji, {:ok, emoji}} <- {:emoji, emoji(emoji)},
         {:message, %Event{} = message} <- {:message, latest_from_user(caller.id)},
         {:topics, {:ok, filing}} <-
           {:topics, Joseph.Topics.for_reaction(caller, message.seq, topics)} do
      Sessions.append_event(caller.id, %{
        type: "reacted_to_user",
        sender: "session/" <> caller.id,
        payload:
          Map.merge(
            %{
              emoji: emoji,
              message: message.seq,
              quote: message |> written() |> masked() |> opening()
            },
            filing
          )
      })
    else
      {:emoji, :error} ->
        {:error, not_an_emoji("emoji", emoji)}

      {:topics, {:error, reason}} ->
        {:error, reason <> ". Nothing was sent."}

      {:message, nil} ->
        {:error,
         "there is no message from the user to react to. Nothing was sent. Say what you " <>
           "have to say with notify_user."}
    end
  end

  # The newest of the messages the user typed that the agent has been
  # given. One that still waits in the queue has not been read, and a
  # reaction the user chose is an answer and no message.
  defp latest_from_user(session_id) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user",
        order_by: [desc: e.seq],
        limit: 50
    )
    |> Enum.find(fn event ->
      event.payload["reaction"] == nil and given?(session_id, event.payload["input_seq"])
    end)
  end

  defp given?(session_id, input_seq) when is_integer(input_seq) do
    Repo.exists?(
      from i in Input,
        where:
          i.session_id == ^session_id and i.seq == ^input_seq and
            i.state in ["sent", "delivered"]
    )
  end

  defp given?(_session_id, _input_seq), do: false

  ## The user reacts to Joseph

  @doc """
  Records that the user answered Joseph's message number `message` (the
  `seq` of its `user_notified` event) with `emoji`, and sends the answer
  to Joseph's session as an input from the user. `meta` may carry the
  `:device` it came from and, as `:decision`, the reference the button was
  drawn with (`Joseph.Needs.Decision`), so that the question is answered
  only as it was then.

  Only an emoji that message offers is taken, and a message is answered
  this way once. Returns `{:ok, input}`. A repeat of the choice already
  made returns the same input and sends nothing more. Otherwise
  `{:error, reason}`, where `reason` is `:not_offered`,
  `{:already_answered, emoji}` (with `nil` for an answer in words),
  `:closed` for a question that Joseph withdrew or asked again or that its
  task settled, `:changed` for one whose pull request changed,
  `:decision_changed` for one that was answered before and is open again
  because that answer never arrived, or a reason `Joseph.Sessions.send_input/2` gives, and
  `explain/1` has words for each. Whether the question is still open is
  decided where the answer is queued (`Joseph.Needs.admit/3`), so a
  button pressed after a reply, or twice at once, sends nothing.

  A conversation that has ended takes no input. A question of such a
  conversation that is still open in the "Needs you" list
  (`Joseph.Needs`) is answered in the conversation in use, as a reply
  that carries the question (`Joseph.Replies`) and whose text is the
  button's emoji and label.
  """
  def choose(session, message, emoji, meta \\ %{})

  def choose(%Session{kind: "coordinator", id: id} = session, message, emoji, meta)
      when is_integer(message) do
    if Session.closed?(session),
      do: choose_earlier(id, message, emoji, meta),
      else: choose_now(id, message, emoji, meta)
  end

  # The label is stored text that goes back into an agent's context, so
  # it is masked, as `body/2` masks it.
  defp choose_earlier(id, message, emoji, meta) do
    with {:ok, _event, option} <- find_option(id, message, emoji) do
      text =
        [option["emoji"], masked(option["label"])] |> Enum.reject(&is_nil/1) |> Enum.join(" ")

      sent = %{
        device: meta[:device],
        idempotency_key: key("reaction:#{id}:#{message}"),
        reply_to: %{session: id, message: message, chosen: option["emoji"]}
      }

      case Joseph.Coordinator.send_message(text, Map.merge(sent, decision(meta))) do
        {:error, :decision_changed} -> {:error, refused(id, message)}
        {:error, :question_settled} -> {:error, settled(id, message)}
        other -> other
      end
    end
  end

  defp choose_now(id, message, emoji, meta) do
    with {:ok, event, option} <- find_option(id, message, emoji) do
      reaction = %{emoji: option["emoji"], label: option["label"], message: message}
      body = body(reaction, event.payload)

      attrs = %{
        body: body,
        sender: "user",
        device: meta[:device],
        idempotency_key: key("reaction:#{message}"),
        reaction: reaction
      }

      case Sessions.send_input(id, Map.merge(attrs, decision(meta))) do
        {:ok, %Input{body: ^body} = input} -> {:ok, input}
        # The key was used before, by another choice for the same message.
        {:ok, %Input{}} -> {:error, {:already_answered, chosen(id, message)}}
        # The question was settled another way: with a reply, or by Joseph.
        {:error, :question_settled} -> {:error, settled(id, message)}
        {:error, :decision_changed} -> {:error, refused(id, message)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # What a button's reference adds to the message. A page from before there
  # were any sends none.
  defp decision(%{decision: ref}) when is_binary(ref),
    do: %{decision: %{action: "answer", refs: [ref]}}

  defp decision(_meta), do: %{}

  # Why the reference of a button is not that of the question now.
  defp refused(session_id, message) do
    if Joseph.Needs.open?(session_id, message),
      do: :decision_changed,
      else: settled(session_id, message)
  end

  # The key of the answer to a question, which is what lets a choice be
  # sent once. An answer that was cancelled, dropped or left undelivered
  # before Joseph had it leaves its question open (`Joseph.Needs`), and
  # its key is used up, so the next answer takes the key with a number
  # after it: how many answers to the question were lost that way.
  defp key(base) do
    lost =
      Repo.aggregate(
        from(i in Input,
          where:
            i.sender == "user" and i.state in ["cancelled", "dropped", "undelivered"] and
              (i.idempotency_key == ^base or like(i.idempotency_key, ^"#{base}:%"))
        ),
        :count
      )

    if lost == 0, do: base, else: "#{base}:#{lost}"
  end

  # Why a settled question takes no answer: the user answered it, with a
  # button or in words, it lapsed, or it was closed with no answer.
  defp settled(session_id, message) do
    case Joseph.Needs.get(session_id, message) do
      %{settled: %{settled_how: how, chosen: emoji}} when how in ["answered", "replied"] ->
        {:already_answered, emoji}

      %{settled: %{settled_how: "lapsed"}} ->
        :lapsed

      %{settled: %{settled_how: "changed"}} ->
        :changed

      _other ->
        :closed
    end
  end

  defp find_option(session_id, message, emoji) do
    with %Event{type: "user_notified"} = event <- Sessions.get_event(session_id, message),
         options when is_list(options) <- event.payload["reactions"],
         %{} = option <- Enum.find(options, &(is_map(&1) and &1["emoji"] == emoji)) do
      {:ok, event, option}
    else
      _ -> {:error, :not_offered}
    end
  end

  defp chosen(session_id, message) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user",
        order_by: [desc: e.seq],
        select: e.payload
    )
    |> Enum.find_value(fn payload ->
      with %{"message" => ^message, "emoji" => emoji} <- payload["reaction"], do: emoji
    end)
  end

  # What Joseph's agent reads. Reports from tasks reach it as JSON objects
  # with a type, and so does this, with the type first.
  defp body(reaction, asked) do
    decides = Joseph.Needs.decides(asked)

    [
      type: "user_reaction",
      emoji: reaction.emoji,
      label: masked(reaction.label),
      message_id: reaction.message,
      message: asked["message"] |> masked() |> opening(),
      decides: if(decides != [], do: decides)
    ]
    |> Enum.reject(fn {_key, value} -> value == nil end)
    |> Jason.OrderedObject.new()
    |> Jason.encode!(pretty: true)
  end

  # What the user wrote in a message. The body is what Joseph was given,
  # which has the list of attachments after the text, so the text as it
  # was written is used where the event kept it. A message that was files
  # alone is told by their names.
  defp written(%Event{payload: payload}) do
    case {payload["text"], payload["attachments"]} do
      {"", [_ | _] = files} -> Enum.map_join(files, ", ", &(&1["name"] || "a file"))
      {text, _files} when is_binary(text) -> text
      _ -> payload["body"]
    end
  end

  # How a message began, which is enough to tell it from the others.
  defp opening(text) when is_binary(text) do
    text = text |> String.split() |> Enum.join(" ")

    if String.length(text) > @quote_length,
      do: String.slice(text, 0, @quote_length) <> "…",
      else: text
  end

  defp opening(_other), do: ""

  defp masked(text) when is_binary(text), do: Joseph.Secrets.masked(text)
  defp masked(other), do: other

  @doc "Why `choose/4` refused, in words for the user."
  def explain(:not_offered), do: "That reaction is not one of the choices for this message."

  def explain({:already_answered, emoji}) when is_binary(emoji),
    do: "This message has already been answered with #{emoji}."

  def explain({:already_answered, _emoji}), do: "This message has already been answered."

  def explain(:closed),
    do: "This question is no longer open, so the answer was not sent."

  def explain(:lapsed) do
    "This question has lapsed and Joseph went on without an answer, so yours was not " <>
      "sent. Send Joseph a message if it should still count."
  end

  def explain(:changed) do
    "A pull request this question was about has changed since, so the answer was not sent. " <>
      "Joseph has been told."
  end

  def explain(:decision_changed) do
    "This question was answered before and that answer never arrived, so it is open again. " <>
      "Nothing was sent this time: press again if this is still your answer."
  end

  def explain({:not_accepting_input, _status}),
    do: "Joseph's conversation has ended, so the reaction was not sent."

  def explain(:unanswered),
    do: "Joseph's session is slow to answer. Press the reaction again: it is sent once at most."

  def explain(_other), do: "The reaction could not be sent."

  ## What a message shows

  @doc """
  The message an event reacts to and the reaction, as `{seq, reaction}`,
  or `nil` for an event that is no reaction. `seq` is the number of the
  event that is the message, and `reaction` is a map with `:emoji` and
  `:label`.
  """
  def target(%{type: "reacted_to_user", payload: %{"message" => seq, "emoji" => emoji}})
      when is_integer(seq) and is_binary(emoji),
      do: {seq, %{emoji: emoji, label: nil}}

  def target(%{
        type: "input_queued",
        sender: "user",
        payload: %{"reaction" => %{"message" => seq, "emoji" => emoji} = reaction}
      })
      when is_integer(seq) and is_binary(emoji),
      do: {seq, %{emoji: emoji, label: reaction["label"]}}

  def target(_event), do: nil

  @doc """
  The reactions in a list of a session's events, oldest first, as a map
  from the number of the message's event to its reaction. Joseph's latest
  reaction to a message is the one that counts, and a choice of the
  user's whose input was cancelled, dropped or left undelivered does not.
  """
  def of(events) do
    {reactions, _inputs} =
      Enum.reduce(events, {%{}, %{}}, fn event, {reactions, inputs} ->
        case {target(event), event} do
          {{seq, reaction}, %{type: "input_queued", payload: %{"input_seq" => input}}} ->
            {Map.put(reactions, seq, reaction), Map.put(inputs, input, seq)}

          {{seq, reaction}, _event} ->
            {Map.put(reactions, seq, reaction), inputs}

          # A choice that never reached Joseph is no answer: its question
          # is open again (`Joseph.Needs`).
          {nil, %{type: type, payload: %{"input_seq" => input}}}
          when type in ["input_cancelled", "input_dropped", "input_undelivered"] and
                 is_map_key(inputs, input) ->
            {Map.delete(reactions, inputs[input]), inputs}

          _other ->
            {reactions, inputs}
        end
      end)

    reactions
  end

  @doc """
  The options a `user_notified` event offers, each a map with `:emoji` and
  `:label`. An event from before there were reactions offers none.
  """
  def offered(%{type: "user_notified", payload: %{"reactions" => options}})
      when is_list(options) do
    for %{"emoji" => emoji} = option <- options, is_binary(emoji) do
      %{emoji: emoji, label: option["label"]}
    end
  end

  def offered(_event), do: []

  @doc "Whether an `input_queued` event is a reaction the user chose and not a typed message."
  def reaction?(%{type: "input_queued", payload: %{"reaction" => %{}}}), do: true
  def reaction?(_event), do: false
end
