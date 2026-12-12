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

  Nothing here reads a whole log or every conversation: a conversation is
  found by its place in the order (`get/2`), a window is read by `seq`
  with a limit (`window/2`), and a search reads the logs newest first, a
  few messages at a time, up to a fixed number of events.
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
  # The fewest characters of text an entry is cut to so that it fits, and
  # the most of every other field: names, labels, projects and senders.
  @min_chars 100
  @max_field 100
  @max_files 10
  @max_options 4
  @default_hits 20
  @max_hits 50
  @title_chars 80
  # The most words a search takes, and the most events one search reads.
  @max_words 8
  @scan_events 50_000
  # How many messages the first round of a search in a conversation spans,
  # at least and at most, and the most any later round does: each spans
  # twice as many as the one before.
  @min_batch 20
  @max_batch 100
  @max_round 2_000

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
  total}`. Options: `:limit` (default 20), `:offset` and `:until` (see
  below).

  Each conversation is a map with `:number`, `:id` (the session's ID),
  `:session`, `:started_at`, `:ended_at`, `:ended` (`"current"`,
  `"reset"`, `"failed"` or `"cancelled"`), `:messages` (how many messages
  the user and Joseph wrote in it), `:compactions`, `:title` (the start
  of the user's first message, or `nil` when there is none) and
  `:masked_title`, the same with secrets taken out of the whole message
  before it was cut, which is the one an agent gets.

  `:until`, one of Joseph's sessions, leaves out every conversation that
  began after it. Joseph's tools pass the caller, so that a call let in
  just before a reset cannot read the conversation the reset began: what
  a session may read is fixed by the session itself, whatever happened
  since its token was checked.
  """
  def list(opts \\ []) do
    scoped = scoped(opts)
    total = Repo.aggregate(scoped, :count)
    limit = opts[:limit] || @default_limit
    offset = opts[:offset] || 0

    pairs =
      scoped
      |> order_by([s], desc: s.created_at, desc: s.id)
      |> limit(^limit)
      |> offset(^offset)
      |> Repo.all()
      |> Enum.with_index()
      |> Enum.map(fn {session, index} -> {session, total - offset - index} end)

    {describe(pairs), total}
  end

  @doc "How many conversations there have been. Takes `:until`, as `list/1` does."
  def count(opts \\ []), do: Repo.aggregate(scoped(opts), :count)

  @doc """
  Conversation number `number`, described as `list/1` does, or `nil`.
  Takes `:until`, as `list/1` does.
  """
  def get(number, opts \\ [])

  def get(number, opts) when is_integer(number) do
    case numbered(number, opts) do
      nil -> nil
      session -> describe_one(session, number)
    end
  end

  def get(_number, _opts), do: nil

  @doc "Whether there is a conversation `number`, without describing it. Takes `:until`."
  def exists?(number, opts \\ []), do: is_integer(number) and numbered(number, opts) != nil

  @doc "The conversation that is Joseph's session `session_id`, or `nil`."
  def for_session(session_id) do
    case Repo.get(Session, session_id) do
      %Session{kind: "coordinator"} = session -> describe_one(session, number(session))
      _ -> nil
    end
  end

  @doc """
  The conversation before `session`, Joseph's session, or `nil` when
  `session` is the first.
  """
  def previous(%Session{} = session) do
    coordinators()
    |> before_session(session)
    |> order_by([s], desc: s.created_at, desc: s.id)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil -> nil
      previous -> describe_one(previous, number(session) - 1)
    end
  end

  @doc "The number conversation `session` has, or `nil` if it is not one."
  def number(%Session{kind: "coordinator"} = session),
    do: coordinators() |> through_session(session) |> Repo.aggregate(:count)

  def number(_session), do: nil

  @doc """
  How many messages and compactions conversation `session_id` holds, up
  to event `through` when it is given, as `%{messages:, compactions:}`.
  A page that follows a conversation counts from here on its own.
  """
  def counts(session_id, through \\ nil) do
    base = from(e in Event, where: e.session_id == ^session_id) |> up_to(through)

    %{
      messages: base |> conversation_messages() |> Repo.aggregate(:count),
      compactions: base |> where([e], e.type == "compacted") |> Repo.aggregate(:count)
    }
  end

  @doc """
  `conversation` with its session, start, end and ending read again, and
  its number and counts left as they are.
  """
  def refresh(%{id: id} = conversation) do
    session = Repo.get!(Session, id)

    %{
      conversation
      | session: session,
        started_at: session.started_at || session.created_at,
        ended_at: session.ended_at,
        ended: ended(session)
    }
  end

  defp coordinators, do: from(s in Session, where: s.kind == "coordinator")

  defp scoped(opts) do
    case opts[:until] do
      %Session{} = session -> coordinators() |> through_session(session)
      nil -> coordinators()
    end
  end

  # The conversations up to and including `session`, and those before it,
  # in the order they are numbered.
  defp through_session(query, %Session{id: id, created_at: at}),
    do: where(query, [s], s.created_at < ^at or (s.created_at == ^at and s.id <= ^id))

  defp before_session(query, %Session{id: id, created_at: at}),
    do: where(query, [s], s.created_at < ^at or (s.created_at == ^at and s.id < ^id))

  # The session that is conversation `number`, read on its own.
  defp numbered(number, opts) when is_integer(number) and number >= 1 do
    scoped(opts)
    |> order_by([s], asc: s.created_at, asc: s.id)
    |> offset(^(number - 1))
    |> limit(1)
    |> Repo.one()
  end

  defp numbered(_number, _opts), do: nil

  defp describe_one(session, number), do: [{session, number}] |> describe() |> hd()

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
        # Nothing in the window, as with a limit of 0: whether there is
        # anything on either side of where it would have been.
        [] when after_seq != nil and before_seq == nil ->
          {any?(up_to(base, after_seq)), any?(ranged)}

        [] ->
          {any?(ranged) or (after_seq != nil and any?(up_to(base, after_seq))),
           before_seq != nil and any?(seq_after(base, before_seq - 1))}

        [first | _] ->
          {any?(seq_before(base, first.seq)), any?(seq_after(base, List.last(events).seq))}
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
  message, so only the log from the first of them on is read, and since
  the latest reaction on a message replaces the others, only the latest
  on each is loaded: one event a message at most.
  """
  def reactions_for(_session_id, []), do: %{}

  def reactions_for(session_id, seqs) do
    latest =
      from(e in Event,
        where: e.session_id == ^session_id and e.seq > ^Enum.min(seqs),
        where:
          (e.type == "reacted_to_user" and
             fragment("json_extract(?, '$.message')", e.payload) in ^seqs) or
            (e.type == "input_queued" and e.sender == "user" and
               fragment("json_extract(?, '$.reaction.message')", e.payload) in ^seqs),
        group_by:
          fragment(
            "CASE WHEN ? = 'reacted_to_user' THEN json_extract(?, '$.message') ELSE json_extract(?, '$.reaction.message') END",
            e.type,
            e.payload,
            e.payload
          ),
        select: max(e.seq)
      )

    from(e in Event,
      where: e.session_id == ^session_id and e.seq in subquery(latest),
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

  defp any?(query), do: Repo.exists?(query)

  ## For agents

  @doc """
  A window of conversation `number` for an agent, newest last.

  Options: `:limit` (entries, default 20, at most 100), `:before` and
  `:after` (event numbers the window lies between), `:max_chars` (the
  most of any one entry's text, default 1000, at most 8000), `:reports`
  (whether reports from tasks and schedules are entries too) and
  `:until`, as `list/1` takes it. The window keeps the last `:limit`
  entries that fall in it, unless `:after` is given without `:before`,
  when it keeps the first.

  Whatever the limit, the entries as JSON come to #{@budget} characters
  at most: the oldest are left out until they fit, and an entry that
  would not fit on its own has its text cut shorter than `:max_chars`.
  The file names, options, reaction and projects of an entry are cut and
  counted too (`size/1`), so no entry can pass the budget. With
  `:result`, a function that makes what the agent is given from the map
  this returns (as `Joseph.MCP.HistoryTools` does), the budget holds for
  that as JSON, the fields beside the entries included.

  With `:seq`, the window is that one entry, and its text from `:offset`
  (in characters of the masked text, default 0) for `:max_chars`, or
  fewer if that would not fit: the entry has `:offset`, `:chars` (the
  length of the whole masked text) and, when more of it is left,
  `:next_offset`. This is how a long entry is read through.

  Returns `{:ok, %{conversation:, entries:, first:, last:, total:,
  earlier:, later:}}`, where `total` is how many entries the conversation
  has and `earlier` and `later` say whether there are entries before the
  first and after the last. `{:error, :not_found}` when there is no such
  conversation, and `{:error, :no_entry}` when `:seq` names no entry.
  """
  def read(number, opts \\ []) do
    case get(number, until: opts[:until]) do
      nil ->
        {:error, :not_found}

      conversation ->
        budget = @budget - overhead(conversation, opts[:result])

        if is_integer(opts[:seq]),
          do: read_entry(conversation, budget, opts),
          else: read_window(conversation, budget, opts)
    end
  end

  # What the result takes as JSON besides its entries, at most: the
  # numbers as long as any can be and each flag as `false`.
  defp overhead(_conversation, nil), do: 0

  defp overhead(conversation, result) when is_function(result, 1) do
    largest = 999_999_999_999

    empty =
      result.(%{
        conversation: conversation,
        entries: [],
        first: largest,
        last: largest,
        total: largest,
        earlier: false,
        later: false
      })

    # The empty list's brackets are counted with the entries.
    size(empty) - 2
  end

  defp read_window(conversation, budget, opts) do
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
      |> Enum.map(&fitted(&1, max_chars, budget))

    kept = within_budget(presented, forwards?, budget)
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

  defp read_entry(conversation, budget, opts) do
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

      {:ok,
       %{
         conversation: conversation,
         entries: [part(entry, text, offset, max_chars, budget)],
         first: seq,
         last: seq,
         total: Repo.aggregate(base, :count),
         earlier: any?(seq_before(base, seq)),
         later: any?(seq_after(base, seq))
       }}
    else
      _ -> {:error, :no_entry}
    end
  end

  # `count` characters of an entry's masked text from `offset`, or fewer
  # when they would not fit the budget as JSON.
  defp part(entry, text, offset, count, budget) do
    chars = String.length(text)

    presented =
      entry
      |> for_agent(@min_chars)
      |> Map.drop([:truncated])
      |> Map.merge(%{text: String.slice(text, offset, count), offset: offset, chars: chars})

    presented =
      if offset + count < chars,
        do: Map.put(presented, :next_offset, offset + count),
        else: presented

    if count > @min_chars and size(presented) + 2 > budget,
      do: part(entry, text, offset, max(div(count, 2), @min_chars), budget),
      else: presented
  end

  defp bounded(value, _default, min, nil) when is_integer(value), do: max(value, min)

  defp bounded(value, _default, min, max) when is_integer(value),
    do: value |> max(min) |> min(max)

  defp bounded(_value, default, _min, _max), do: default

  # Leaves out entries until the window fits the budget as a JSON list:
  # the oldest, or the newest when the window was asked for forwards from
  # `after`. One entry is always kept, and `fitted/2` has made each fit.
  defp within_budget(window, forwards?, budget) do
    ordered = if forwards?, do: Enum.reverse(window), else: window
    sized = Enum.map(ordered, &{&1, size(&1)})
    # The brackets and the commas between the entries count too.
    total = Enum.sum_by(sized, &elem(&1, 1)) + max(length(sized) - 1, 0) + 2
    kept = sized |> drop_until_fits(total, budget) |> Enum.map(&elem(&1, 0))
    if forwards?, do: Enum.reverse(kept), else: kept
  end

  defp drop_until_fits([_one] = window, _size, _budget), do: window
  defp drop_until_fits(window, size, budget) when size <= budget, do: window

  defp drop_until_fits([{_entry, entry_size} | rest], size, budget),
    do: drop_until_fits(rest, size - entry_size - 1, budget)

  defp drop_until_fits([], _size, _budget), do: []

  @doc """
  How many characters `entry` (or a list of them) takes as JSON, which is
  how an agent is given it: every field counts, its text, its time, its
  file names, reactions, options and projects alike, and so does the
  escaping JSON adds.
  """
  def size(entry), do: entry |> Jason.encode!() |> String.length()

  # An entry as an agent gets it, cut further than `max_chars` if it would
  # not otherwise fit the budget on its own.
  defp fitted(entry, max_chars, budget) do
    presented = for_agent(entry, max_chars)

    if max_chars > @min_chars and size(presented) + 2 > budget,
      do: fitted(entry, max(div(max_chars, 2), @min_chars), budget),
      else: presented
  end

  # An entry as an agent gets it: every string with secrets taken out, the
  # text then cut to `max_chars`, and only the fields that say something.
  # Every other field is cut too (`@max_files` names and so on, each of
  # `@max_field` characters), so that what an entry holds besides its
  # text can never fill the budget.
  defp for_agent(entry, max_chars) do
    [presented] = Transcript.present([%{text: entry.text}], max_chars)

    base =
      %{
        seq: entry.seq,
        at: entry.at,
        kind: entry.kind,
        from: field(entry.from),
        text: presented.text
      }
      |> Map.merge(Map.take(presented, [:truncated, :chars]))

    entry
    |> Map.take([:attachments, :reaction, :options, :projects])
    |> Enum.reduce(base, fn
      {_key, value}, acc when value in [nil, []] ->
        acc

      {:attachments, files}, acc ->
        Map.put(acc, :attachments, some(files, @max_files, &field(file_name(&1)), "files"))

      {:reaction, reaction}, acc ->
        Map.put(acc, :reaction, choice(reaction))

      {:options, options}, acc ->
        Map.put(acc, :options, some(options, @max_options, &choice/1, "options"))

      {:projects, projects}, acc ->
        Map.put(acc, :about, some(projects, @max_files, &field/1, "projects"))
    end)
  end

  # The first `max` of a list, each made by `fun`, and a last item that
  # says how many more there were.
  defp some(list, max, fun, noun) do
    shown = list |> Enum.take(max) |> Enum.map(fun)

    case length(list) - max do
      more when more > 0 -> shown ++ ["(#{more} more #{noun})"]
      _ -> shown
    end
  end

  defp file_name(%{} = file), do: to_string(file["name"] || file["stored_name"] || "")
  defp file_name(_other), do: ""

  # An emoji, with its label when it has one.
  defp choice(%{emoji: emoji, label: label}) when is_binary(label) and label != "",
    do: field(to_string(emoji) <> " " <> label)

  defp choice(%{emoji: emoji}), do: field(to_string(emoji))

  # A string other than the text, masked, then cut.
  defp field(text) do
    masked = Transcript.redact(to_string(text))

    if String.length(masked) > @max_field,
      do: String.slice(masked, 0, @max_field - 1) <> "…",
      else: masked
  end

  ## Search

  @doc """
  The messages of every conversation that hold each word of `query`,
  whatever the case (compared after full Unicode case folding, so
  `STRASSE` finds `Straße`), newest first by when they were written,
  across every conversation.

  Options: `:limit` (default 20, at most 50), `:conversation`, a number,
  to search that one alone, `:until`, as `list/1` takes it,
  `:scan_events`, the most events to read (for tests, which can also set
  `config :joseph, :history_scan_events`), and `:masked`,
  which matches and returns the text with secrets taken out, as an agent
  must have it: a word that is only inside a secret finds nothing.

  At most #{@max_words} words are taken; a query with more is
  `{:error, :too_many_words}`. A search reads the conversations from
  their newest events back, always next in the one whose unread events
  may be the newest, a few messages at a time and twice as many in each
  later round of a conversation, and stops as soon as it has the hits it
  wants and nothing unread can be newer than them, or after
  #{@scan_events} events, so its cost does not grow with the archive.
  `complete: false` says it stopped there while a conversation it had not
  finished could still hold a hit newer than those it has, and
  `unsearched` gives the numbers of those conversations, newest first.

  Returns `{:ok, %{hits:, more:, complete:, unsearched:, scanned:}}`,
  where `scanned` is how many events it read, or `{:error, :not_found}`
  when `:conversation` names no conversation. Each hit is a map with
  `:conversation` (its number), `:seq`, `:at`, `:from`, `:text` (the
  whole message) and `:words`, the words searched for. A query with no
  words finds nothing.
  """
  def search(query, opts \\ []) do
    words = query |> to_string() |> String.split()
    limit = opts[:limit] |> bounded(@default_hits, 1, @max_hits)
    wanted = limit + 1
    masked? = opts[:masked] == true
    folded = Enum.map(words, &fold/1)

    cond do
      length(words) > @max_words ->
        {:error, :too_many_words}

      words == [] ->
        {:ok, %{hits: [], more: false, complete: true, unsearched: [], scanned: 0}}

      true ->
        with {:ok, cursors} <- cursors(opts) do
          scan = %{
            words: words,
            folded: folded,
            filters: filters(folded, masked?),
            masked?: masked?,
            wanted: wanted,
            # Few rows at a time, so a search that wants one hit decodes
            # few messages; more when it wants more.
            batch: wanted |> max(@min_batch) |> min(@max_batch),
            budget:
              opts[:scan_events] ||
                Application.get_env(:joseph, :history_scan_events, @scan_events)
          }

          cursors = Enum.map(cursors, &Map.put(&1, :batch, scan.batch))
          {hits, left, scanned} = scan(cursors, scan, [], 0)

          # A conversation left unread is unsearched unless all it has
          # left is older than the last hit wanted.
          unsearched =
            case Enum.at(hits, wanted - 1) do
              nil -> left
              last -> Enum.filter(left, &(&1.bound >= hit_key(last)))
            end

          {:ok,
           %{
             hits: Enum.take(hits, limit),
             more: length(hits) > limit,
             complete: unsearched == [],
             unsearched: unsearched |> Enum.map(& &1.number) |> Enum.sort(:desc),
             scanned: scanned
           }}
        end
    end
  end

  # Where to start reading each conversation: its newest event, and when
  # that was written, which no unread event of it can be newer than. One
  # query reads them with the numbers, the sessions' IDs and times alone.
  defp cursors(opts) do
    numbered =
      scoped(opts)
      |> order_by([s], asc: s.created_at, asc: s.id)
      |> select([s], %{
        id: s.id,
        top: fragment("(SELECT max(seq) FROM events WHERE session_id = ?)", s.id),
        at:
          type(
            fragment(
              "(SELECT inserted_at FROM events WHERE session_id = ? ORDER BY seq DESC LIMIT 1)",
              s.id
            ),
            :utc_datetime_usec
          )
      })
      |> Repo.all()
      |> Enum.with_index(1)
      |> Enum.map(fn {cursor, number} -> Map.put(cursor, :number, number) end)

    chosen =
      case opts[:conversation] do
        nil -> numbered
        number -> Enum.filter(numbered, &(&1.number == number))
      end

    if opts[:conversation] != nil and chosen == [] do
      {:error, :not_found}
    else
      {:ok,
       for %{top: top, at: %DateTime{} = at} = cursor <- chosen, is_integer(top) and top > 0 do
         Map.put(cursor, :bound, key(at, cursor.number, top))
       end}
    end
  end

  # Merges the conversations newest first. Each round reads the next few
  # messages of the conversation whose unread events may be the newest,
  # and the search stops once it has the hits it wants and no unread event
  # anywhere can come before the last of them. Returns the hits, newest
  # first, the conversations it did not finish and how many events it read.
  #
  # Where a round ends is found from the messages alone, before the words
  # narrow them in SQL, and the rounds grow by themselves. The narrowing
  # looks at the raw text, which in a masked search may hold a word the
  # masked text does not, so it may choose which rows are decoded and
  # nothing else: were it to end a round, the order of the reading, and
  # with it what a search that runs out of events finds, would depend on
  # what the secrets hold.
  defp scan([], _scan, hits, scanned), do: {hits, [], scanned}

  defp scan(cursors, scan, hits, scanned) do
    newest = Enum.max_by(cursors, & &1.bound)

    cond do
      length(hits) >= scan.wanted and
          newest.bound < hits |> Enum.at(scan.wanted - 1) |> hit_key() ->
        {hits, cursors, scanned}

      scan.budget <= 0 ->
        {hits, cursors, scanned}

      true ->
        rest = List.delete(cursors, newest)
        low = max(newest.top - scan.budget, 0)

        marks =
          from(e in Event,
            where: e.session_id == ^newest.id and e.seq > ^low and e.seq <= ^newest.top,
            order_by: [desc: e.seq],
            limit: ^newest.batch,
            select: {e.seq, e.inserted_at}
          )
          |> conversation_messages()
          |> Repo.all()

        # Either a full batch of messages, read down to the last, or
        # everything down to `low`.
        {bottom, bound} =
          case List.last(marks) do
            {seq, at} when length(marks) == newest.batch ->
              {seq - 1, key(at, newest.number, seq - 1)}

            {_seq, at} ->
              {low, key(at, newest.number, low)}

            nil ->
              {low, newest.bound}
          end

        rows =
          from(e in Event,
            where: e.session_id == ^newest.id and e.seq > ^bottom and e.seq <= ^newest.top,
            order_by: [desc: e.seq]
          )
          |> conversation_messages()
          |> prefilter(scan.filters)
          |> Repo.all()

        found = Enum.flat_map(rows, &hit(&1, newest.number, scan))
        hits = Enum.sort_by(hits ++ found, &hit_key/1, :desc)
        read = newest.top - bottom
        scan = %{scan | budget: scan.budget - read}

        next = %{newest | top: bottom, bound: bound, batch: min(newest.batch * 2, @max_round)}
        cursors = if bottom <= 0, do: rest, else: [next | rest]

        scan(cursors, scan, hits, scanned + read)
    end
  end

  # The order of the search: when an event was written, then the later
  # conversation, then the later event.
  defp key(%DateTime{} = at, number, seq), do: {DateTime.to_unix(at, :microsecond), number, seq}

  defp hit_key(hit), do: key(hit.at, hit.conversation, hit.seq)

  defp hit(event, number, scan) do
    {from, text} =
      if event.type == "user_notified",
        do: {"joseph", to_string(event.payload["message"])},
        else: {"user", user_text(event)}

    text = if scan.masked?, do: Transcript.redact(text), else: text
    folded = fold(text)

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

  @doc "`text` with full Unicode case folding, as search compares it."
  def fold(text), do: text |> :string.casefold() |> IO.chardata_to_string()

  # What narrows the query in SQL before each message is matched in
  # Elixir. SQLite's LIKE folds ASCII letters alone, and case folding can
  # turn other letters into ASCII (the Kelvin sign into k, ß into ss), so
  # a word's LIKE is only trusted on a text of ASCII alone: a text with
  # anything else in it is always matched in Elixir. A folded word that is
  # not ASCII can only be in such a text. A masked search matches the text
  # with secrets replaced, and a word that the replacement could have
  # made, or that runs into it, is not narrowed at all, since the raw text
  # does not hold it. So the SQL keeps every message the match would.
  defp filters(folded, masked?) do
    for word <- folded, not (masked? and marker_overlap?(word)) do
      if ascii?(word), do: {:like, "%" <> escape_like(word) <> "%"}, else: :not_ascii
    end
  end

  @markers Enum.map(["[redacted]", "[private key redacted]"], &String.downcase/1)

  # Whether `word` could be found in a masked text only because of what
  # `Joseph.Transcript.redact/1` put there: it is in a marker, holds one,
  # or begins or ends with part of one.
  defp marker_overlap?(word) do
    Enum.any?(@markers, fn marker ->
      String.contains?(marker, word) or String.contains?(word, marker) or
        overlaps?(marker, word) or overlaps?(word, marker)
    end)
  end

  # Whether some end of `a` is the beginning of `b`.
  defp overlaps?(a, b) do
    longest = min(byte_size(a), byte_size(b))

    Enum.any?(1..longest//1, fn n ->
      binary_part(a, byte_size(a) - n, n) == binary_part(b, 0, n)
    end)
  end

  defp ascii?(word), do: word |> String.to_charlist() |> Enum.all?(&(&1 < 128))

  # The text of a message in SQL is
  # coalesce(json_extract(payload, '$.message'), '$.text', '$.body'),
  # written out each time, since a fragment must be one literal string. A
  # text is all ASCII when it is as long in bytes as in characters.
  defp prefilter(query, filters) do
    Enum.reduce(filters, query, fn
      {:like, pattern}, query ->
        where(
          query,
          [e],
          fragment(
            "(coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body')) LIKE ? ESCAPE '\\' OR length(CAST(coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body')) AS BLOB)) != length(coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body'))))",
            e.payload,
            e.payload,
            e.payload,
            ^pattern,
            e.payload,
            e.payload,
            e.payload,
            e.payload,
            e.payload,
            e.payload
          )
        )

      :not_ascii, query ->
        where(
          query,
          [e],
          fragment(
            "length(CAST(coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body')) AS BLOB)) != length(coalesce(json_extract(?, '$.message'), json_extract(?, '$.text'), json_extract(?, '$.body')))",
            e.payload,
            e.payload,
            e.payload,
            e.payload,
            e.payload,
            e.payload
          )
        )
    end)
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  @doc """
  The part of `text` round the first of `words` it holds, about `max`
  characters, as a list of `{part, matched?}`, so that a page can mark the
  words. Ellipses mark text left out at either end. Words are found as
  `search/2` finds them, after case folding, so `STRASSE` marks `Straße`.
  """
  def snippet(text, words, max \\ 200) do
    line = text |> String.split() |> Enum.join(" ")
    graphemes = String.graphemes(line)
    count = length(graphemes)

    start =
      case found(graphemes, words) do
        [] -> 0
        ranges -> ranges |> Enum.map(&elem(&1, 0)) |> Enum.min()
      end

    # A third of the room before the first word found.
    from = max(start - div(max, 3), 0)
    part = graphemes |> Enum.slice(from, max) |> mark(words)

    part = if from > 0, do: [{"…", false} | part], else: part
    if from + max < count, do: part ++ [{"…", false}], else: part
  end

  # The parts of `graphemes`, joined, each marked as within a word found or
  # not, with neighbours of the same kind put together.
  defp mark(graphemes, words) do
    within =
      graphemes
      |> found(words)
      |> Enum.flat_map(fn {first, last} -> Enum.to_list(first..last//1) end)
      |> MapSet.new()

    graphemes
    |> Enum.with_index()
    |> Enum.chunk_by(fn {_grapheme, index} -> MapSet.member?(within, index) end)
    |> Enum.map(fn [{_, index} | _] = chunk ->
      {Enum.map_join(chunk, &elem(&1, 0)), MapSet.member?(within, index)}
    end)
  end

  # Where `words` are in `graphemes` after case folding, as ranges of
  # grapheme indexes, first and last. Folding is done a grapheme at a
  # time, which gives the same text as folding the whole, so a place in
  # the folded text leads back to a grapheme; a match that begins or ends
  # inside one (`s` in `ß`) takes in the whole of it.
  defp found(graphemes, words) do
    folded = Enum.map(graphemes, &fold/1)
    haystack = Enum.join(folded)
    # The byte at which each grapheme's folding ends, in order.
    ends = folded |> Enum.scan(0, &(byte_size(&1) + &2)) |> List.to_tuple()

    for word <- words,
        needle = fold(word),
        needle != "",
        {at, length} <- :binary.matches(haystack, needle) do
      {grapheme_at(ends, at), grapheme_at(ends, at + length - 1)}
    end
  end

  # The index of the grapheme whose folding holds byte `at`: the first
  # whose end is past it.
  defp grapheme_at(ends, at), do: grapheme_at(ends, at, 0, tuple_size(ends) - 1)

  defp grapheme_at(_ends, _at, low, high) when low >= high, do: low

  defp grapheme_at(ends, at, low, high) do
    middle = div(low + high, 2)

    if elem(ends, middle) > at,
      do: grapheme_at(ends, at, low, middle),
      else: grapheme_at(ends, at, middle + 1, high)
  end
end
