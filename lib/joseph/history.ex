defmodule Joseph.History do
  @moduledoc """
  The history of Joseph's conversations with the user.

  Each conversation is one of Joseph's sessions (kind `coordinator`). A
  reset (`Joseph.Coordinator.restart/1`) cancels the session in use and
  starts another, and a session whose agent fails is followed by a new one
  when the user next writes. Sessions are never deleted and their event
  logs only grow, so every conversation is already kept, whole, by the
  event log. This module reads it back: it numbers the conversations from
  1 in the order they began, and draws each one's messages from its
  events, as the dashboard draws the conversation in use.

  A compaction (issue #48) keeps the same session, so it does not end a
  conversation: it shows in it as a `compacted` entry where it happened,
  and `compactions` counts them.

  Nothing here is a table of its own. The numbers are worked out from the
  sessions' creation times each time, which is stable because no session
  is ever removed.

  What a conversation holds:

    * the user's messages (`input_queued` from `user`, leaving out the
      reactions they chose, which are shown on the message they answer)
    * Joseph's messages (`user_notified`)
    * reports from tasks and schedules, and the server's own messages to
      Joseph, which are inputs from any other sender. The web app leaves
      them out, as the live conversation does, and the tools give them
      only when asked.
    * compactions (`compacted`)

  What goes to an agent (`read/2`, `search/2`, `recent/2`) has obvious
  secrets taken out (`Joseph.Transcript.redact/1`) and is cut to size.
  """

  import Ecto.Query

  alias Joseph.Reactions
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Transcript

  @default_limit 20
  @max_limit 100
  @default_chars 1_000
  @max_chars 8_000
  # The most characters one `read/2` hands over, all entries together.
  # The oldest entries of a window are left out until it fits.
  @budget 24_000
  @default_hits 20
  @max_hits 50
  @title_chars 80

  @doc "The limits of `read/2` and `search/2`, for the tools' descriptions."
  def limits do
    %{
      default_limit: @default_limit,
      max_limit: @max_limit,
      default_chars: @default_chars,
      max_chars: @max_chars,
      budget: @budget,
      default_hits: @default_hits,
      max_hits: @max_hits
    }
  end

  ## Conversations

  @doc """
  One page of the conversations, newest first, as `{conversations,
  total}`. Options: `:limit` (default 20) and `:offset`.

  Each conversation is a map with `:number`, `:id` (the session's ID),
  `:session`, `:started_at`, `:ended_at`, `:ended` (`"current"`,
  `"reset"`, `"failed"` or `"cancelled"`), `:messages` (how many messages
  the user and Joseph wrote in it), `:compactions` and `:title` (the start
  of the user's first message, or `nil` when there is none).
  """
  def list(opts \\ []) do
    numbered = numbered()
    total = length(numbered)
    limit = opts[:limit] || @default_limit
    offset = opts[:offset] || 0

    page = numbered |> Enum.reverse() |> Enum.drop(offset) |> Enum.take(limit)
    {describe(page), total}
  end

  @doc "How many conversations there have been."
  def count, do: Repo.aggregate(coordinators(), :count)

  @doc "Conversation number `number`, described as `list/1` does, or `nil`."
  def get(number) when is_integer(number) do
    case Enum.find(numbered(), &match?({_session, ^number}, &1)) do
      nil -> nil
      pair -> pair |> List.wrap() |> describe() |> hd()
    end
  end

  def get(_number), do: nil

  @doc "The conversation that is Joseph's session `session_id`, or `nil`."
  def for_session(session_id) do
    case Enum.find(numbered(), fn {session, _number} -> session.id == session_id end) do
      nil -> nil
      pair -> pair |> List.wrap() |> describe() |> hd()
    end
  end

  @doc """
  The conversation before `session`, Joseph's session, or `nil` when
  `session` is the first.
  """
  def previous(%Session{id: id}) do
    numbered()
    |> Enum.take_while(fn {session, _number} -> session.id != id end)
    |> List.last()
    |> case do
      nil -> nil
      pair -> pair |> List.wrap() |> describe() |> hd()
    end
  end

  @doc "The number conversation `session` has, or `nil` if it is not one."
  def number(%Session{id: id}) do
    Enum.find_value(numbered(), fn {session, number} -> if session.id == id, do: number end)
  end

  defp coordinators, do: from(s in Session, where: s.kind == "coordinator")

  # Every conversation, oldest first, with its number.
  defp numbered do
    coordinators()
    |> order_by([s], asc: s.created_at, asc: s.id)
    |> Repo.all()
    |> Enum.with_index(1)
  end

  defp describe([]), do: []

  defp describe(pairs) do
    ids = Enum.map(pairs, fn {session, _number} -> session.id end)
    counts = message_counts(ids)
    compactions = compaction_counts(ids)

    for {session, number} <- pairs do
      %{
        number: number,
        id: session.id,
        session: session,
        started_at: session.started_at || session.created_at,
        ended_at: session.ended_at,
        ended: ended(session),
        messages: Map.get(counts, session.id, 0),
        compactions: Map.get(compactions, session.id, 0),
        title: title(session.id)
      }
    end
  end

  # Messages the user and Joseph wrote, by session, in one query.
  defp message_counts(ids) do
    from(e in Event, where: e.session_id in ^ids, group_by: e.session_id)
    |> conversation_messages()
    |> select([e], {e.session_id, count(e.seq)})
    |> Repo.all()
    |> Map.new()
  end

  defp compaction_counts(ids) do
    from(e in Event,
      where: e.session_id in ^ids and e.type == "compacted",
      group_by: e.session_id,
      select: {e.session_id, count(e.seq)}
    )
    |> Repo.all()
    |> Map.new()
  end

  # The events that are messages of the conversation: what the user typed
  # (not a reaction they chose) and what Joseph said to them.
  defp conversation_messages(query) do
    where(
      query,
      [e],
      e.type == "user_notified" or
        (e.type == "input_queued" and e.sender == "user" and
           fragment("json_extract(?, '$.reaction') IS NULL", e.payload))
    )
  end

  # The start of the first message the user wrote, on one line.
  defp title(session_id) do
    from(e in Event,
      where: e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user",
      where: fragment("json_extract(?, '$.reaction') IS NULL", e.payload),
      order_by: e.seq,
      limit: 1
    )
    |> Repo.one()
    |> case do
      nil -> nil
      event -> event |> user_text() |> one_line(@title_chars)
    end
  end

  @doc "`text` on one line, cut to `max` characters with an ellipsis."
  def one_line(text, max) when is_binary(text) do
    line = text |> String.split() |> Enum.join(" ")

    cond do
      line == "" -> nil
      String.length(line) <= max -> line
      true -> String.slice(line, 0, max - 1) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end

  # How a conversation ended: still in use, reset by the user, failed, or
  # cancelled some other way.
  defp ended(%Session{} = session) do
    if Session.closed?(session) do
      from(e in Event,
        where: e.session_id == ^session.id and e.type == "status_changed",
        where:
          fragment("json_extract(?, '$.to') IN ('completed', 'failed', 'cancelled')", e.payload),
        order_by: [desc: e.seq],
        limit: 1
      )
      |> Repo.one()
      |> case do
        %Event{payload: %{"reason" => "new conversation"}} -> "reset"
        %Event{payload: %{"to" => "failed"}} -> "failed"
        _ -> "cancelled"
      end
    else
      "current"
    end
  end

  ## Entries

  @doc """
  The entries of a conversation from its events, oldest first. Each is a
  map with `:seq` (its event's number, which stays its number), `:at`,
  `:kind` and what that kind carries:

    * `"message"`: `:from` (`"user"` or `"joseph"`), `:text`,
      `:attachments` (the user's files, as the event records them),
      `:reaction` (Joseph's on a message of the user's, or the user's
      choice among a message's options, a map with `:emoji` and `:label`),
      `:options` (what a message of Joseph's offered), `:projects` and
      `:tasks` (what a message of Joseph's is about)
    * `"report"`: `:from` (the sender, such as `session/<id>` or
      `schedule/<id>`) and `:text`, the input's body. Only with
      `reports: true`.
    * `"compacted"`: where the harness replaced the conversation so far
      with a summary.
  """
  def entries(events, opts \\ []) do
    reports? = Keyword.get(opts, :reports, false)
    reactions = Reactions.of(events)

    for event <- events, entry = entry(event, reactions, reports?), do: entry
  end

  defp entry(%Event{type: "input_queued", sender: "user"} = event, reactions, _reports?) do
    unless Reactions.reaction?(event) do
      %{
        seq: event.seq,
        at: event.inserted_at,
        kind: "message",
        from: "user",
        text: user_text(event),
        attachments: List.wrap(event.payload["attachments"]),
        reaction: reactions[event.seq],
        options: [],
        projects: [],
        tasks: []
      }
    end
  end

  defp entry(%Event{type: "input_queued"} = event, _reactions, true) do
    %{
      seq: event.seq,
      at: event.inserted_at,
      kind: "report",
      from: event.sender,
      text: to_string(event.payload["body"])
    }
  end

  defp entry(%Event{type: "user_notified"} = event, reactions, _reports?) do
    %{
      seq: event.seq,
      at: event.inserted_at,
      kind: "message",
      from: "joseph",
      text: to_string(event.payload["message"]),
      attachments: [],
      reaction: reactions[event.seq],
      options: Reactions.offered(event),
      projects: strings(event.payload["projects"]),
      tasks: strings(event.payload["tasks"])
    }
  end

  defp entry(%Event{type: "compacted"} = event, _reactions, _reports?) do
    %{seq: event.seq, at: event.inserted_at, kind: "compacted", from: "server", text: ""}
  end

  defp entry(_event, _reactions, _reports?), do: nil

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_other), do: []

  # What the user wrote: the text without the server's list of files,
  # which the body has after it.
  defp user_text(%Event{payload: payload}),
    do: to_string(payload["text"] || payload["body"])

  ## For agents

  @doc """
  A window of conversation `number` for an agent, newest last.

  Options: `:limit` (entries, default 20, at most 100), `:before` and
  `:after` (event numbers the window lies between), `:max_chars` (the
  most of any one entry, default 1000, at most 8000) and `:reports`
  (whether reports from tasks and schedules are entries too). The window
  keeps the last `:limit` entries that fall in it, unless `:after` is
  given without `:before`, when it keeps the first. Whatever the limit,
  the oldest entries are left out until all of them come to 24,000
  characters or fewer.

  Returns `{:ok, %{conversation:, entries:, first:, last:, total:,
  earlier:, later:}}`, where `total` is how many entries the conversation
  has and `earlier` and `later` say whether there are entries before the
  first and after the last. `{:error, :not_found}` when there is no such
  conversation.
  """
  def read(number, opts \\ []) do
    case get(number) do
      nil ->
        {:error, :not_found}

      conversation ->
        all =
          conversation.id
          |> Sessions.list_events()
          |> entries(reports: opts[:reports] == true)

        limit = opts[:limit] |> bounded(@default_limit, 0, @max_limit)
        max_chars = opts[:max_chars] |> bounded(@default_chars, 1, @max_chars)
        after_seq = opts[:after]
        before_seq = opts[:before]

        in_range =
          Enum.filter(all, fn entry ->
            (after_seq == nil or entry.seq > after_seq) and
              (before_seq == nil or entry.seq < before_seq)
          end)

        window =
          if after_seq != nil and before_seq == nil,
            do: Enum.take(in_range, limit),
            else: Enum.take(in_range, -limit)

        window = window |> Enum.map(&for_agent(&1, max_chars)) |> within_budget(after_seq)
        first = List.first(window)
        last = List.last(window)

        {:ok,
         %{
           conversation: conversation,
           entries: window,
           first: first && first.seq,
           last: last && last.seq,
           total: length(all),
           earlier:
             Enum.any?(all, &(first && &1.seq < first.seq)) or
               (window == [] and in_range != []),
           later: Enum.any?(all, &(last && &1.seq > last.seq))
         }}
    end
  end

  defp bounded(value, _default, min, max) when is_integer(value),
    do: value |> max(min) |> min(max)

  defp bounded(_value, default, _min, _max), do: default

  # Leaves out entries until the window fits the budget: the oldest, or
  # the newest when the window was asked for forwards from `after`. One
  # entry is always kept.
  defp within_budget(window, after_seq) do
    ordered = if after_seq != nil, do: Enum.reverse(window), else: window
    kept = drop_until_fits(ordered, Enum.sum_by(ordered, &size/1))
    if after_seq != nil, do: Enum.reverse(kept), else: kept
  end

  defp drop_until_fits([_one] = window, _size), do: window
  defp drop_until_fits(window, size) when size <= @budget, do: window
  defp drop_until_fits([first | rest], size), do: drop_until_fits(rest, size - size(first))
  defp drop_until_fits([], _size), do: []

  defp size(entry), do: String.length(entry.text)

  # An entry as an agent gets it: the text with secrets taken out and cut
  # to `max_chars`, and only the fields that say something.
  defp for_agent(entry, max_chars) do
    [presented] = Transcript.present([%{text: entry.text}], max_chars)

    base =
      %{seq: entry.seq, at: entry.at, kind: entry.kind, from: entry.from, text: presented.text}
      |> Map.merge(Map.take(presented, [:truncated, :chars]))

    entry
    |> Map.take([:attachments, :reaction, :options, :projects])
    |> Enum.reduce(base, fn
      {_key, value}, acc when value in [nil, []] ->
        acc

      {:attachments, files}, acc ->
        Map.put(acc, :attachments, Enum.map(files, &(&1["name"] || &1["stored_name"])))

      {:reaction, %{emoji: emoji, label: label}}, acc ->
        Map.put(acc, :reaction, if(label, do: "#{emoji} #{label}", else: emoji))

      {:options, options}, acc ->
        Map.put(
          acc,
          :options,
          Enum.map(options, &if(&1.label, do: "#{&1.emoji} #{&1.label}", else: &1.emoji))
        )

      {:projects, projects}, acc ->
        Map.put(acc, :about, projects)
    end)
  end

  @doc """
  The last `count` messages of a conversation, for an agent: as `read/2`
  gives them, each cut to `max_chars`.
  """
  def recent(%{id: id}, count, max_chars \\ 400) do
    id
    |> Sessions.list_events()
    |> entries()
    |> Enum.filter(&(&1.kind == "message"))
    |> Enum.take(-count)
    |> Enum.map(&for_agent(&1, max_chars))
  end

  ## Search

  @doc """
  The messages of every conversation that hold each word of `query`,
  whatever the case (SQLite's LIKE folds ASCII letters), newest first.
  Options: `:limit` (default 20, at most 50) and `:conversation`, a
  number, to search that one alone.

  Returns `{hits, more?}`. Each hit is a map with `:conversation` (its
  number), `:seq`, `:at`, `:from`, `:text` (the whole message) and
  `:words`, the words searched for. A query with no words finds nothing.
  """
  def search(query, opts \\ []) do
    words = query |> to_string() |> String.split() |> Enum.take(8)
    limit = opts[:limit] |> bounded(@default_hits, 1, @max_hits)

    if words == [] do
      {[], false}
    else
      numbers = Map.new(numbered(), fn {session, number} -> {session.id, number} end)

      sessions =
        case opts[:conversation] do
          nil ->
            Map.keys(numbers)

          number ->
            for {id, ^number} <- numbers, do: id
        end

      base =
        from(e in Event, where: e.session_id in ^sessions)
        |> conversation_messages()
        |> order_by([e], desc: e.inserted_at, desc: e.seq)
        |> limit(^(limit + 1))

      events =
        words
        |> Enum.reduce(base, fn word, query ->
          pattern = "%" <> escape_like(word) <> "%"

          where(
            query,
            [e],
            fragment(
              "coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body')) LIKE ? ESCAPE '\\'",
              e.payload,
              e.payload,
              e.payload,
              ^pattern
            )
          )
        end)
        |> Repo.all()

      hits =
        for event <- Enum.take(events, limit) do
          {from, text} =
            if event.type == "user_notified",
              do: {"joseph", to_string(event.payload["message"])},
              else: {"user", user_text(event)}

          %{
            conversation: numbers[event.session_id],
            seq: event.seq,
            at: event.inserted_at,
            from: from,
            text: text,
            words: words
          }
        end

      {hits, length(events) > limit}
    end
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  @doc """
  The part of `text` round the first of `words` it holds, about `max`
  characters, as a list of `{part, matched?}`, so that a page can mark the
  words. Ellipses mark text left out at either end.
  """
  def snippet(text, words, max \\ 200) do
    line = text |> String.split() |> Enum.join(" ")
    lower = String.downcase(line)

    start =
      words
      |> Enum.map(&:binary.match(lower, String.downcase(&1)))
      |> Enum.flat_map(fn
        {at, _length} -> [at]
        :nomatch -> []
      end)
      |> Enum.min(fn -> 0 end)

    # Back to the start of a character, then a third of the room before it.
    start = lower |> binary_part(0, start) |> String.length()
    from = max(start - div(max, 3), 0)
    part = String.slice(line, from, max)

    part =
      (if(from > 0, do: "…", else: "") <> part) <>
        if from + max < String.length(line), do: "…", else: ""

    mark(part, words)
  end

  defp mark(text, words) do
    pattern =
      words
      |> Enum.map(&Regex.escape/1)
      |> Enum.join("|")
      |> then(&Regex.compile!("(" <> &1 <> ")", "iu"))

    pattern
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(&{&1, Regex.match?(pattern, &1)})
  end
end
