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
    * compactions (`compacted`), and compactions that did not happen
      (`compact_failed`)

  What goes to an agent (`read/2`, `search/2` with `masked: true`, and a
  conversation's `masked_title`) has obvious secrets taken out
  (`Joseph.Transcript.redact/1`) from every string it holds before it is
  cut to size, and a search for an agent matches the masked text.

  Nothing here reads a whole log: a window is read by `seq` with a limit
  (`window/2`), and a search reads the logs newest first in ranges of
  `seq`, up to a fixed number of events.
  """

  import Ecto.Query

  alias Joseph.Reactions
  alias Joseph.Repo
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
  # The most words a search takes, and the most events one search reads,
  # in ranges of `@scan_chunk` numbers of one conversation at a time.
  @max_words 8
  @scan_events 50_000
  @scan_chunk 5_000

  @doc "The limits of `read/2` and `search/2`, for the tools' descriptions."
  def limits do
    %{
      default_limit: @default_limit,
      max_limit: @max_limit,
      default_chars: @default_chars,
      max_chars: @max_chars,
      budget: @budget,
      default_hits: @default_hits,
      max_hits: @max_hits,
      max_words: @max_words,
      scan_events: @scan_events
    }
  end

  ## Conversations

  @doc """
  One page of the conversations, newest first, as `{conversations,
  total}`. Options: `:limit` (default 20) and `:offset`.

  Each conversation is a map with `:number`, `:id` (the session's ID),
  `:session`, `:started_at`, `:ended_at`, `:ended` (`"current"`,
  `"reset"`, `"failed"` or `"cancelled"`), `:messages` (how many messages
  the user and Joseph wrote in it), `:compactions`, `:title` (the start
  of the user's first message, or `nil` when there is none) and
  `:masked_title`, the same with secrets taken out of the whole message
  before it was cut, which is the one an agent gets.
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
      {title, masked_title} = titles(session.id)

      %{
        number: number,
        id: session.id,
        session: session,
        started_at: session.started_at || session.created_at,
        ended_at: session.ended_at,
        ended: ended(session),
        messages: Map.get(counts, session.id, 0),
        compactions: Map.get(compactions, session.id, 0),
        title: title,
        masked_title: masked_title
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

  # The start of the first message the user wrote, on one line, as it
  # stands and with secrets taken out. The whole message is masked before
  # it is cut, so a secret the cut would break still matches.
  defp titles(session_id) do
    from(e in Event,
      where: e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user",
      where: fragment("json_extract(?, '$.reaction') IS NULL", e.payload),
      order_by: e.seq,
      limit: 1
    )
    |> Repo.one()
    |> case do
      nil ->
        {nil, nil}

      event ->
        text = user_text(event)
        {one_line(text, @title_chars), text |> Transcript.redact() |> one_line(@title_chars)}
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
    * `"compact_failed"`: a compaction that did not happen, with the
      reason as `:text`.

  The reactions come from `events` unless `:reactions` gives them, as
  `Joseph.Reactions.of/1` does (`window/2` reads them for its events).
  """
  def entries(events, opts \\ []) do
    reports? = Keyword.get(opts, :reports, false)
    reactions = Keyword.get_lazy(opts, :reactions, fn -> Reactions.of(events) end)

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

  defp entry(%Event{type: "compact_failed", payload: payload} = event, _reactions, _reports?) do
    reason = to_string(payload["reason"] || "")

    text =
      case payload["message"] do
        message when is_binary(message) and message != "" -> reason <> ": " <> message
        _ -> reason
      end

    %{seq: event.seq, at: event.inserted_at, kind: "compact_failed", from: "server", text: text}
  end

  defp entry(_event, _reactions, _reports?), do: nil

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_other), do: []

  # What the user wrote: the text without the server's list of files,
  # which the body has after it.
  defp user_text(%Event{payload: payload}),
    do: to_string(payload["text"] || payload["body"])

  ## Windows

  @doc """
  A window of the events of Joseph's session `session_id` that are entries
  (see `entries/2`), read by `seq` with a limit, so a long conversation is
  never read whole.

  Options: `:limit` (default 20), `:before` and `:after` (event numbers
  the window lies between), `:through` (the last event number to look at,
  for a page that follows the rest as it arrives) and `:reports`. The
  window keeps the last `:limit` events of the range, unless `:after` is
  given without `:before`, when it keeps the first.

  Returns a map with `:events`, oldest first, `:reactions` (the reactions
  on them, from wherever they are in the log) and `:earlier` and `:later`,
  whether the conversation has entries before the first and after the
  last (up to `:through`).
  """
  def window(session_id, opts \\ []) do
    reports? = opts[:reports] == true
    limit = opts[:limit] || @default_limit
    after_seq = opts[:after]
    before_seq = opts[:before]
    through = opts[:through]

    base = entry_events(session_id, reports?) |> up_to(through)
    ranged = base |> seq_after(after_seq) |> seq_before(before_seq)

    events =
      if after_seq != nil and before_seq == nil do
        ranged |> order_by([e], asc: e.seq) |> limit(^limit) |> Repo.all()
      else
        ranged |> order_by([e], desc: e.seq) |> limit(^limit) |> Repo.all() |> Enum.reverse()
      end

    {earlier, later} =
      case events do
        [] ->
          {before_seq != nil and after_seq == nil and exists?(ranged), false}

        [first | _] ->
          {exists?(seq_before(base, first.seq)), exists?(seq_after(base, List.last(events).seq))}
      end

    %{
      events: events,
      reactions: reactions_for(session_id, Enum.map(events, & &1.seq)),
      earlier: earlier,
      later: later
    }
  end

  @doc "The number of the latest event of session `session_id`, or 0."
  def last_seq(session_id) do
    from(e in Event, where: e.session_id == ^session_id, select: max(e.seq))
    |> Repo.one()
    |> Kernel.||(0)
  end

  @doc """
  The reactions on the messages numbered `seqs` in session `session_id`,
  as `Joseph.Reactions.of/1` gives them. A reaction comes after its
  message, so only the log from the first of them on is read.
  """
  def reactions_for(_session_id, []), do: %{}

  def reactions_for(session_id, seqs) do
    from(e in Event,
      where: e.session_id == ^session_id and e.seq > ^Enum.min(seqs),
      where:
        (e.type == "reacted_to_user" and
           fragment("json_extract(?, '$.message')", e.payload) in ^seqs) or
          (e.type == "input_queued" and e.sender == "user" and
             fragment("json_extract(?, '$.reaction.message')", e.payload) in ^seqs),
      order_by: e.seq
    )
    |> Repo.all()
    |> Reactions.of()
  end

  # The events of a session that are entries: the user's messages (not a
  # reaction they chose), Joseph's, compactions, and with `reports?` every
  # other input.
  defp entry_events(session_id, reports?) do
    inputs =
      if reports?,
        do:
          dynamic(
            [e],
            e.type == "input_queued" and
              (e.sender != "user" or
                 fragment("json_extract(?, '$.reaction') IS NULL", e.payload))
          ),
        else:
          dynamic(
            [e],
            e.type == "input_queued" and e.sender == "user" and
              fragment("json_extract(?, '$.reaction') IS NULL", e.payload)
          )

    entries = dynamic([e], e.type in ["user_notified", "compacted", "compact_failed"] or ^inputs)

    from(e in Event, where: e.session_id == ^session_id, where: ^entries)
  end

  defp seq_after(query, nil), do: query
  defp seq_after(query, seq), do: where(query, [e], e.seq > ^seq)

  defp seq_before(query, nil), do: query
  defp seq_before(query, seq), do: where(query, [e], e.seq < ^seq)

  defp up_to(query, nil), do: query
  defp up_to(query, seq), do: where(query, [e], e.seq <= ^seq)

  defp exists?(query), do: Repo.exists?(query)

  ## For agents

  @doc """
  A window of conversation `number` for an agent, newest last.

  Options: `:limit` (entries, default 20, at most 100), `:before` and
  `:after` (event numbers the window lies between), `:max_chars` (the
  most of any one entry, default 1000, at most 8000) and `:reports`
  (whether reports from tasks and schedules are entries too). The window
  keeps the last `:limit` entries that fall in it, unless `:after` is
  given without `:before`, when it keeps the first. Whatever the limit,
  the oldest entries are left out until every string in them comes to
  24,000 characters or fewer.

  With `:seq`, the window is that one entry, and its text from `:offset`
  (in characters of the masked text, default 0) for `:max_chars`: the
  entry has `:offset`, `:chars` (the length of the whole masked text) and,
  when more of it is left, `:next_offset`. This is how a long entry is
  read through.

  Returns `{:ok, %{conversation:, entries:, first:, last:, total:,
  earlier:, later:}}`, where `total` is how many entries the conversation
  has and `earlier` and `later` say whether there are entries before the
  first and after the last. `{:error, :not_found}` when there is no such
  conversation, and `{:error, :no_entry}` when `:seq` names no entry.
  """
  def read(number, opts \\ []) do
    case get(number) do
      nil ->
        {:error, :not_found}

      conversation ->
        if is_integer(opts[:seq]),
          do: read_entry(conversation, opts),
          else: read_window(conversation, opts)
    end
  end

  defp read_window(conversation, opts) do
    reports? = opts[:reports] == true
    limit = opts[:limit] |> bounded(@default_limit, 0, @max_limit)
    max_chars = opts[:max_chars] |> bounded(@default_chars, 1, @max_chars)
    after_seq = opts[:after]
    forwards? = after_seq != nil and opts[:before] == nil

    window =
      window(conversation.id,
        reports: reports?,
        limit: limit,
        before: opts[:before],
        after: after_seq
      )

    presented =
      window.events
      |> entries(reports: reports?, reactions: window.reactions)
      |> Enum.map(&for_agent(&1, max_chars))

    kept = within_budget(presented, forwards?)
    dropped? = length(kept) < length(presented)
    first = List.first(kept)
    last = List.last(kept)

    {:ok,
     %{
       conversation: conversation,
       entries: kept,
       first: first && first.seq,
       last: last && last.seq,
       total: conversation.id |> entry_events(reports?) |> Repo.aggregate(:count),
       earlier: window.earlier or (dropped? and not forwards?),
       later: window.later or (dropped? and forwards?)
     }}
  end

  defp read_entry(conversation, opts) do
    reports? = opts[:reports] == true
    seq = opts[:seq]
    max_chars = opts[:max_chars] |> bounded(@default_chars, 1, @max_chars)
    offset = opts[:offset] |> bounded(0, 0, nil)
    base = entry_events(conversation.id, reports?)

    with %Event{} = event <- base |> where([e], e.seq == ^seq) |> Repo.one(),
         [entry] <-
           entries([event],
             reports: reports?,
             reactions: reactions_for(conversation.id, [seq])
           ) do
      text = Transcript.redact(entry.text)
      chars = String.length(text)
      part = String.slice(text, offset, max_chars)

      presented =
        entry
        |> for_agent(max_chars)
        |> Map.drop([:truncated])
        |> Map.merge(%{text: part, offset: offset, chars: chars})
        |> then(fn presented ->
          if offset + max_chars < chars,
            do: Map.put(presented, :next_offset, offset + max_chars),
            else: presented
        end)

      {:ok,
       %{
         conversation: conversation,
         entries: [presented],
         first: seq,
         last: seq,
         total: Repo.aggregate(base, :count),
         earlier: exists?(seq_before(base, seq)),
         later: exists?(seq_after(base, seq))
       }}
    else
      _ -> {:error, :no_entry}
    end
  end

  defp bounded(value, _default, min, nil) when is_integer(value), do: max(value, min)

  defp bounded(value, _default, min, max) when is_integer(value),
    do: value |> max(min) |> min(max)

  defp bounded(_value, default, _min, _max), do: default

  # Leaves out entries until the window fits the budget: the oldest, or
  # the newest when the window was asked for forwards from `after`. One
  # entry is always kept.
  defp within_budget(window, forwards?) do
    ordered = if forwards?, do: Enum.reverse(window), else: window
    kept = drop_until_fits(ordered, Enum.sum_by(ordered, &size/1))
    if forwards?, do: Enum.reverse(kept), else: kept
  end

  defp drop_until_fits([_one] = window, _size), do: window
  defp drop_until_fits(window, size) when size <= @budget, do: window
  defp drop_until_fits([first | rest], size), do: drop_until_fits(rest, size - size(first))
  defp drop_until_fits([], _size), do: []

  @doc """
  How many characters an entry as an agent gets it holds: every string in
  it, its text, file names, reactions, options and projects alike.
  """
  def size(entry) when is_map(entry), do: entry |> Map.values() |> Enum.sum_by(&size/1)
  def size(list) when is_list(list), do: Enum.sum_by(list, &size/1)
  def size(text) when is_binary(text), do: String.length(text)
  def size(_other), do: 0

  # An entry as an agent gets it: every string with secrets taken out, the
  # text then cut to `max_chars`, and only the fields that say something.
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
        Map.put(acc, :attachments, Enum.map(files, &mask(file_name(&1))))

      {:reaction, reaction}, acc ->
        Map.put(acc, :reaction, choice(reaction))

      {:options, options}, acc ->
        Map.put(acc, :options, Enum.map(options, &choice/1))

      {:projects, projects}, acc ->
        Map.put(acc, :about, Enum.map(projects, &mask/1))
    end)
  end

  defp file_name(%{} = file), do: to_string(file["name"] || file["stored_name"] || "")
  defp file_name(_other), do: ""

  # An emoji, with its label when it has one.
  defp choice(%{emoji: emoji, label: label}) when is_binary(label) and label != "",
    do: mask(to_string(emoji) <> " " <> label)

  defp choice(%{emoji: emoji}), do: mask(to_string(emoji))

  defp mask(text), do: Transcript.redact(text)

  ## Search

  @doc """
  The messages of every conversation that hold each word of `query`,
  whatever the case (compared after Unicode case folding), newest first.

  Options: `:limit` (default 20, at most 50), `:conversation`, a number,
  to search that one alone, `:scan_events`, the most events to read (for
  tests), and `:masked`, which matches and returns the
  text with secrets taken out, as an agent must have it: a word that is
  only inside a secret finds nothing.

  At most #{@max_words} words are taken; a query with more is
  `{:error, :too_many_words}`. A search reads the conversations newest
  first and stops after #{@scan_events} events, so its cost does not
  grow with the archive; `complete: false` says it stopped before it had
  read them all and found what it wanted.

  Returns `{:ok, %{hits:, more:, complete:}}`. Each hit is a map with
  `:conversation` (its number), `:seq`, `:at`, `:from`, `:text` (the
  whole message) and `:words`, the words searched for. A query with no
  words finds nothing.
  """
  def search(query, opts \\ []) do
    words = query |> to_string() |> String.split()
    limit = opts[:limit] |> bounded(@default_hits, 1, @max_hits)

    cond do
      length(words) > @max_words ->
        {:error, :too_many_words}

      words == [] ->
        {:ok, %{hits: [], more: false, complete: true}}

      true ->
        numbered = numbered()

        conversations =
          case opts[:conversation] do
            nil -> Enum.reverse(numbered)
            number -> Enum.filter(numbered, &match?({_session, ^number}, &1))
          end

        scan = %{
          words: words,
          folded: Enum.map(words, &String.downcase/1),
          like: like(words),
          masked?: opts[:masked] == true,
          wanted: limit + 1,
          budget: opts[:scan_events] || @scan_events
        }

        {hits, complete?} = scan(conversations, scan, [])

        {:ok,
         %{
           hits: Enum.take(hits, limit),
           more: length(hits) > limit,
           complete: complete? or length(hits) > limit
         }}
    end
  end

  # Reads each conversation from its newest event back, a range of
  # numbers at a time, until it has the hits it wants or has read as many
  # events as it may. Returns the hits, newest first, and whether it read
  # everything it was asked to.
  defp scan([], _scan, hits), do: {hits, true}
  defp scan(_conversations, %{wanted: wanted}, hits) when length(hits) >= wanted, do: {hits, true}
  defp scan(_conversations, %{budget: budget}, hits) when budget <= 0, do: {hits, false}

  defp scan([{session, number} | rest] = conversations, scan, hits) do
    top = Map.get(scan, :top) || last_seq(session.id)

    if top <= 0 do
      scan(rest, Map.delete(scan, :top), hits)
    else
      bottom = max(top - min(@scan_chunk, scan.budget), 0)

      found =
        from(e in Event,
          where: e.session_id == ^session.id and e.seq > ^bottom and e.seq <= ^top,
          order_by: [desc: e.seq]
        )
        |> conversation_messages()
        |> where_like(scan.like)
        |> Repo.all()
        |> Enum.flat_map(&hit(&1, number, scan))

      scan = %{scan | budget: scan.budget - (top - bottom)}
      hits = hits ++ found

      if bottom == 0,
        do: scan(rest, Map.delete(scan, :top), hits),
        else: scan(conversations, Map.put(scan, :top, bottom), hits)
    end
  end

  defp hit(event, number, scan) do
    {from, text} =
      if event.type == "user_notified",
        do: {"joseph", to_string(event.payload["message"])},
        else: {"user", user_text(event)}

    text = if scan.masked?, do: Transcript.redact(text), else: text
    folded = String.downcase(text)

    if Enum.all?(scan.folded, &String.contains?(folded, &1)) do
      [
        %{
          conversation: number,
          seq: event.seq,
          at: event.inserted_at,
          from: from,
          text: text,
          words: scan.words
        }
      ]
    else
      []
    end
  end

  # SQLite's LIKE folds only ASCII letters, so only words of ASCII alone
  # narrow the query; every word is then matched again on the text with
  # Unicode case folding.
  defp like(words) do
    for word <- words, ascii?(word), do: "%" <> escape_like(word) <> "%"
  end

  defp ascii?(word), do: word |> String.to_charlist() |> Enum.all?(&(&1 < 128))

  defp where_like(query, patterns) do
    Enum.reduce(patterns, query, fn pattern, query ->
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
