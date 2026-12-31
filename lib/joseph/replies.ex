defmodule Joseph.Replies do
  @moduledoc """
  A message from the user that replies to one of Joseph's messages, so
  that the user need not say which message they mean.

  The user picks the message with its Reply button on the dashboard.
  `resolve/2` checks that it is a message of Joseph's (a `user_notified`
  event) in the conversation the reply goes to and gives the reference,
  `%{message: seq, quote: opening}`, which `Joseph.Coordinator.send_message/2`
  passes to `Joseph.Sessions.send_input/2` as `:reply_to`.

  `prepare/1` runs last on every input, after `Joseph.Attachments.prepare/1`
  and `Joseph.Topics.prepare/1`. Any `<joseph-reply-to` or
  `</joseph-reply-to` in the body is rewritten to begin `&lt;`, so only the
  server can write the line. For a reply it then puts the line first:

      <joseph-reply-to message_id="57">How Joseph's message began</joseph-reply-to>

  `message_id` is the seq that `notify_user` returned for the message, as
  in a `user_reaction`, and the text is how the message began, on one
  line, cut to 200 characters. A question is carried whole, with the
  choices its buttons offered. The message is stored text that the reply
  brings back into the agent's context, maybe long after it was written,
  so it is masked whole (`Joseph.Secrets`) before it is cut. The `input_queued` event keeps the
  reference as `reply_to` (`payload/2`), which the conversation draws on
  the user's message, and from which `Joseph.Topics.project/1` files the
  reply under the topics of the message it answers.

  A question of an earlier conversation that is still open in the "Needs
  you" list (`Joseph.Needs`) can be answered too, with a reply or with one
  of its buttons (`Joseph.Reactions.choose/4`). The conversation it was
  asked in takes no more input, so the answer goes to the one in use,
  whose agent never saw the question. The line then carries the question
  itself and the choices, and says where it is from:

      <joseph-reply-to message_id="57" conversation="earlier">The question Choices offered: 👍 Yes; 👎 No</joseph-reply-to>

  and the reference keeps the earlier conversation's session and number
  (`session`, `conversation`) and the emoji of a button (`chosen`).

  A message can be replied to again, also when it is a question that has an
  answer or is over. The line of such a further reply says what came
  before it, in one of two attributes that `follow/2` adds as the input is
  queued: `first_answer`, the answer the question got, masked and cut like
  the quote, or `closed`, the `settled_how` of a question that closed
  without one (`Joseph.Needs.Need`):

      <joseph-reply-to message_id="57" first_answer="👍 Yes">The question…</joseph-reply-to>
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Sessions.Session

  @quote_length 200
  @snippet_length 60

  @doc "The most characters of a message's opening that a reply keeps."
  def quote_length, do: @quote_length

  @doc """
  The reference to message `seq` of the session `session_id`, as
  `{:ok, %{message: seq, quote: opening}}`, or `:error` when that is not a
  message of Joseph's to the user.
  """
  def resolve(session_id, seq) when is_integer(seq) do
    case Sessions.get_event(session_id, seq) do
      %Event{type: "user_notified", payload: payload} ->
        text = masked(payload["message"])
        reply = %{message: seq, quote: opening(text)}

        {:ok,
         if(match?([_ | _], payload["reactions"]),
           do: Map.put(reply, :question, whole(text, payload)),
           else: reply
         )}

      _other ->
        :error
    end
  end

  # A message named with its session: one of the conversation in use, or
  # one of a conversation that has ended, which is carried whole.
  def resolve(session_id, %{session: session_id, message: seq}), do: resolve(session_id, seq)

  def resolve(_session_id, %{session: earlier, message: seq} = reference)
      when is_binary(earlier) and is_integer(seq) do
    with %Session{kind: "coordinator"} = session <- Sessions.get_session(earlier),
         true <- Session.closed?(session),
         %Event{type: "user_notified", payload: payload} <- Sessions.get_event(earlier, seq) do
      text = masked(payload["message"])

      {:ok,
       %{
         message: seq,
         quote: opening(text),
         question: whole(text, payload),
         session: earlier,
         conversation: session.conversation,
         chosen: reference[:chosen]
       }}
    else
      _ -> :error
    end
  end

  def resolve(_session_id, _seq), do: :error

  defp whole(text, payload), do: text <> choices(payload["reactions"])

  # The choices the question's buttons offered, which the agent that
  # reads the answer never saw either. Labels are stored text, so they
  # are masked like the question.
  defp choices(options) when is_list(options) do
    offered =
      for %{"emoji" => emoji} = option <- options, is_binary(emoji) do
        [emoji, masked(option["label"])] |> Enum.filter(&is_binary/1) |> Enum.join(" ")
      end

    if offered == [], do: "", else: " Choices offered: " <> Enum.join(offered, "; ")
  end

  defp choices(_options), do: ""

  defp masked(text) when is_binary(text), do: Joseph.Secrets.masked(text)
  defp masked(other), do: other

  @doc """
  What an input from the user is given to the agent as, as
  `Joseph.Sessions.send_input/2` takes it: the body with look-alikes of
  the line escaped, and the line first for a reply. Keeps the user's own
  text as `:text` when the body changes. An input from anyone else keeps
  no `:reply_to`.
  """
  def prepare(%{body: body, sender: "user"} = attrs) when is_binary(body) do
    escaped = escape(body)

    {body, attrs} =
      case attrs[:reply_to] do
        %{message: seq, quote: quote} = reply when is_integer(seq) and is_binary(quote) ->
          {line(reply) <> "\n\n" <> escaped, attrs}

        _none ->
          {escaped, Map.delete(attrs, :reply_to)}
      end

    if body == attrs.body,
      do: attrs,
      else: attrs |> Map.put(:text, attrs[:text] || attrs.body) |> Map.put(:body, body)
  end

  def prepare(attrs), do: Map.delete(attrs, :reply_to)

  @doc "Adds the reference `prepare/1` kept to the payload of an `input_queued` event."
  def payload(payload, %{reply_to: %{message: seq, quote: quote} = reply}) do
    earlier =
      for key <- [:session, :conversation, :chosen], reply[key] != nil, into: %{} do
        {key, reply[key]}
      end

    Map.put(payload, :reply_to, Map.merge(%{message: seq, quote: quote}, earlier))
  end

  def payload(payload, _attrs), do: payload

  @doc "The line that tells Joseph's agent which message a reply answers."
  def line(%{message: seq, quote: quote} = reply) do
    earlier = if reply[:session], do: ~s( conversation="earlier"), else: ""

    ~s(<joseph-reply-to message_id="#{seq}"#{earlier}>) <>
      escape_tags(reply[:question] || quote) <> "</joseph-reply-to>"
  end

  @doc """
  `body`, which begins with the line of a reply, with what came before the
  reply in that line: `earlier` has `answer`, the first answer's words, or
  `closed`, how the question was settled without one.
  """
  def follow("<joseph-reply-to " <> _ = body, earlier) do
    mark =
      case earlier do
        %{answer: words} -> ~s( first_answer="#{words |> masked() |> opening() |> attribute()}")
        %{closed: how} -> ~s( closed="#{how}")
      end

    # Nothing before the first ">" is anybody's text.
    [line, rest] = String.split(body, ">", parts: 2)
    line <> mark <> ">" <> rest
  end

  @doc "`body` without what `follow/2` added to it."
  def unmarked(body) do
    Regex.replace(
      ~r/\A(<joseph-reply-to message_id="\d+"(?: conversation="earlier")?) (?:first_answer|closed)="[^"]*">/,
      body,
      "\\1>"
    )
  end

  defp attribute(text) do
    for {char, entity} <- [{"&", "&amp;"}, {"\"", "&quot;"}, {"<", "&lt;"}, {">", "&gt;"}],
        reduce: text,
        do: (text -> String.replace(text, char, entity))
  end

  @doc """
  `text` with every `<joseph-reply-to` and `</joseph-reply-to` in it
  rewritten to begin `&lt;`, so that nothing in it opens or closes the line.
  """
  def escape(text) when is_binary(text),
    do: Regex.replace(~r/<(?=\/?\s*joseph-reply-to)/i, text, "&lt;")

  # The opening of Joseph's message opens or closes no block of the
  # server's at all.
  defp escape_tags(text), do: Regex.replace(~r/<(?=\/?\s*joseph-)/i, text, "&lt;")

  @doc """
  The reference an `input_queued` event holds, as `%{message: seq, quote:
  text, conversation: number}`, or `nil` for a message that replies to
  nothing. `conversation` is `nil` unless the message answered is in an
  earlier conversation, and is then that conversation's number.
  """
  def of(%{payload: payload}) when is_map(payload) do
    case field(payload, "reply_to") do
      %{} = reply ->
        seq = field(reply, "message")
        quote = field(reply, "quote")
        earlier = Map.get(reply, "conversation") || Map.get(reply, :conversation)

        if is_integer(seq) do
          %{
            message: seq,
            quote: if(is_binary(quote), do: quote, else: ""),
            conversation: if(is_integer(earlier), do: earlier)
          }
        end

      _ ->
        nil
    end
  end

  def of(_event), do: nil

  # A payload has string keys when read from the database and atom keys
  # when the event has just been written.
  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  end

  @doc """
  How a message began, which is enough to tell it from the others: its
  white space made single spaces, cut to `quote_length/0` characters.
  """
  def opening(text, length \\ @quote_length)

  def opening(text, length) when is_binary(text) do
    text = text |> String.split() |> Enum.join(" ")

    if String.length(text) > length,
      do: String.slice(text, 0, length) <> "…",
      else: text
  end

  def opening(_other, _length), do: ""

  @doc """
  The opening of a message as the web app shows it in a line: the
  Markdown marks taken out, cut to about #{@snippet_length} characters.
  """
  def snippet(text, length \\ @snippet_length) when is_binary(text) do
    text =
      text
      |> String.replace(~r/!\[([^\]]*)\]\([^)]*\)/u, "\\1")
      |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/u, "\\1")
      |> String.replace(~r/\*+|__|~~|`+/u, "")
      |> String.replace(~r/(^|\s)(#+|>|[-+]|\d+\.)\s+/u, "\\1")
      |> String.replace("…", "")
      |> String.split()
      |> Enum.join(" ")

    if String.length(text) > length, do: cut(text, length) <> "…", else: text
  end

  # Cut at the last space within `length` when that keeps most of it, and
  # without the punctuation the cut leaves at its end.
  defp cut(text, length) do
    part = String.slice(text, 0, length + 1)

    part =
      case Regex.run(~r/^(.*)\s\S*$/su, part) do
        [_, words] -> if String.length(words) >= div(length * 2, 3), do: words, else: part
        nil -> part
      end

    part = String.slice(part, 0, length)
    Regex.replace(~r/[\s,;:.]+$/u, part, "")
  end
end
