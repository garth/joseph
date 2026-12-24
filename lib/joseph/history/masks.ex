defmodule Joseph.History.Masks do
  @moduledoc """
  The masked copies of the events of Joseph's conversations, which are
  all an agent reads of them (`Joseph.History`). An event is masked once,
  after it is written, and its copy kept in `event_masks`
  (`Joseph.History.Mask`); the event itself is never changed, and the web
  app goes on showing it as it was.

  A copy holds only what an agent can be given of its event, every string
  masked with `Joseph.Secrets` (`project/1` says which fields): a field
  left out there is never copied, so a field added to a payload later
  stays out of agent reads until it is added here. A string that cannot
  be scanned in full is withheld, and the copy says why in `withheld`.

  Only the events of Joseph's sessions (kind `coordinator`) of the types
  in `types/0` get a copy. `Joseph.History.Masker` makes the copy of a new
  one as soon as it is written, and sweeps for those with none, one made
  under another `version/0`, or one withheld for a reason that may pass
  on another try (`retried/0`: the scan ran out of time, or failed), at
  boot and every hour. `sweep/1` does the same at once, as tests and the
  backfill do.

  One event cannot hold up the others: an event whose copy cannot be
  made (its payload is not what the projection expects) gets a copy that
  withholds everything, marked `error`, and a batch the database refuses
  is written again one row at a time, so only the rows it refuses are
  left without a copy (`write/1` names them).

  A read fails closed: an event with no copy of the current version is
  given to an agent as `pending/0`, with its fields left out (`swap/1`),
  and a search never sees it.
  """

  import Ecto.Query

  alias Joseph.History.Mask
  alias Joseph.Repo
  alias Joseph.Secrets
  alias Joseph.Sessions.{Event, Session}

  @types ~w(input_queued user_notified reacted_to_user compact_failed)

  # A hash of this module's source, so that any change to what a copy
  # holds (`project/1`) or how it is made makes every copy again.
  @projection :crypto.hash(:sha256, File.read!(__ENV__.file))
              |> Base.encode16(case: :lower)
              |> binary_part(0, 8)

  # Why a string may be withheld that another try may not repeat: the
  # scan ran past its deadline on a busy machine, or failed.
  @retried ~w(timeout error)

  # How many times, at most, a copy is made under one version while it
  # keeps being withheld for one of those reasons: the first time, the
  # masker's five live retries and two sweeps. After that it stays
  # withheld until the version changes, so a text that always runs out of
  # time costs this much once, and not five seconds in every sweep.
  @max_tries 8

  @pending "[not yet checked for secrets]"

  # How long one string may take to scan here, where nobody waits on it.
  @timeout 5_000

  @batch 200

  @doc "The types of event that get a masked copy."
  def types, do: @types

  @doc "What an agent is given in place of an event that has no current copy."
  def pending, do: @pending

  @doc """
  The version a copy must have to be read: the rule set's
  (`Joseph.Secrets.version/0`) and this module's.
  """
  def version, do: Secrets.version() <> "." <> @projection

  @doc """
  The reasons for withholding that a sweep tries again: `timeout` and
  `error`, which depend on how busy the machine was. A text too large or
  past the match limit is withheld again on every try, so it is not.
  """
  def retried, do: @retried

  @doc """
  The most times a copy is made under one version while it keeps being
  withheld for a reason in `retried/0`. A copy's `withheld` counts them:
  `timeout` the first time, then `timeout:2` and so on; one marked
  `timeout:#{@max_tries}` is not tried again under this version. The
  count runs on across the reasons, so a copy that fails by turns for a
  timeout and an error (`timeout`, `error:2`, `timeout:3`) stops at the
  same limit.
  """
  def max_tries, do: @max_tries

  # The `withheld` values a sweep and the masker try again.
  @tried_again for reason <- @retried,
                   tries <- 1..(@max_tries - 1),
                   do: if(tries == 1, do: reason, else: "#{reason}:#{tries}")

  @doc "The values of `withheld` that are made again: a reason in `retried/0` short of `max_tries/0`."
  def tried_again, do: @tried_again

  @doc "Whether `event` is of a type that gets a copy (its session must be Joseph's too)."
  def maskable?(%Event{type: type}), do: type in @types

  ## Making copies

  @doc """
  The fields of an event an agent may be given, before masking, as
  `{kind, payload}`. `kind` is `user` (a message the user typed),
  `reaction` (the user's choice among a message's options), `report` (any
  other input), `joseph` (a message of Joseph's), `joseph_reaction` or
  `compact_failed`.
  """
  def project(%Event{type: "input_queued", sender: "user", payload: payload}) do
    case payload["reaction"] do
      %{} = reaction ->
        {"reaction",
         %{
           "reaction" =>
             take(reaction, %{"message" => :integer, "emoji" => :string, "label" => :string})
         }}

      _ ->
        files =
          for %{} = file <- List.wrap(payload["attachments"]),
              name = file["name"] || file["stored_name"],
              is_binary(name),
              do: %{"name" => name}

        {"user",
         %{"text" => to_string(payload["text"] || payload["body"]), "attachments" => files}}
    end
  end

  def project(%Event{type: "input_queued", payload: payload}),
    do: {"report", %{"body" => to_string(payload["body"])}}

  def project(%Event{type: "user_notified", payload: payload}) do
    options =
      for %{} = option <- List.wrap(payload["reactions"]),
          do: take(option, %{"emoji" => :string, "label" => :string})

    {"joseph",
     %{
       "message" => to_string(payload["message"]),
       "reactions" => options,
       "projects" => Enum.filter(List.wrap(payload["projects"]), &is_binary/1)
     }}
  end

  def project(%Event{type: "reacted_to_user", payload: payload}),
    do: {"joseph_reaction", take(payload, %{"message" => :integer, "emoji" => :string})}

  def project(%Event{type: "compact_failed", payload: payload}),
    do: {"compact_failed", take(payload, %{"reason" => :string, "message" => :string})}

  defp take(map, fields) do
    for {key, kind} <- fields, value = map[key], kind?(value, kind), into: %{}, do: {key, value}
  end

  defp kind?(value, :integer), do: is_integer(value)
  defp kind?(value, :string), do: is_binary(value)

  @doc """
  The masked copy of `event`, as the fields of a `Joseph.History.Mask`
  row. Every string of the projection, and the sender, is masked, each
  with a deadline (`:timeout`, five seconds by default).
  """
  def make(%Event{} = event, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    {kind, fields} = project(event)
    {payload, reasons} = mask_value(fields, timeout, [])
    {sender, reasons} = mask_value(event.sender, timeout, reasons)

    %{
      session_id: event.session_id,
      seq: event.seq,
      version: version(),
      kind: kind,
      payload: payload,
      sender: sender,
      folded: folded(kind, payload),
      withheld: withheld(reasons),
      inserted_at: DateTime.utc_now()
    }
  rescue
    _exception -> withheld_copy(event)
  end

  # Why the copy withholds a string, the first reason found, but one that
  # another try may not repeat before any other, so that the sweep tries
  # it again.
  defp withheld(reasons) do
    reasons |> Enum.reverse() |> Enum.sort_by(&(&1 not in @retried)) |> List.first()
  end

  # The copy of an event that could not be made: every field an agent
  # would read is the placeholder, and nothing is searched.
  defp withheld_copy(%Event{} = event) do
    placeholder = Secrets.withheld(:error, "")

    %{
      session_id: event.session_id,
      seq: event.seq,
      version: version(),
      kind: kind_of(event),
      payload: blank_payload(event, placeholder),
      sender: placeholder,
      folded: nil,
      withheld: "error",
      inserted_at: DateTime.utc_now()
    }
  end

  defp kind_of(%Event{type: "input_queued", sender: "user", payload: payload}) do
    if is_map(payload) and is_map(payload["reaction"]), do: "reaction", else: "user"
  end

  defp kind_of(%Event{type: "input_queued"}), do: "report"
  defp kind_of(%Event{type: "user_notified"}), do: "joseph"
  defp kind_of(%Event{type: "reacted_to_user"}), do: "joseph_reaction"
  defp kind_of(%Event{type: "compact_failed"}), do: "compact_failed"

  defp mask_value(text, timeout, reasons) when is_binary(text) do
    case Secrets.mask(text, timeout: timeout) do
      {:ok, masked} -> {masked, reasons}
      {:error, reason} -> {Secrets.withheld(reason, text), [Atom.to_string(reason) | reasons]}
    end
  end

  defp mask_value(%{} = map, timeout, reasons) do
    Enum.reduce(map, {%{}, reasons}, fn {key, value}, {acc, reasons} ->
      {value, reasons} = mask_value(value, timeout, reasons)
      {Map.put(acc, key, value), reasons}
    end)
  end

  defp mask_value(list, timeout, reasons) when is_list(list) do
    {items, reasons} =
      Enum.reduce(list, {[], reasons}, fn item, {acc, reasons} ->
        {item, reasons} = mask_value(item, timeout, reasons)
        {[item | acc], reasons}
      end)

    {Enum.reverse(items), reasons}
  end

  defp mask_value(other, _timeout, reasons), do: {other, reasons}

  # The text a search matches: a message's, casefolded as
  # `Joseph.History.fold/1` does it. Only messages are searched.
  defp folded("user", payload), do: Joseph.History.fold(payload["text"])
  defp folded("joseph", payload), do: Joseph.History.fold(payload["message"])
  defp folded(_kind, _payload), do: nil

  @doc """
  Masks `events` and keeps their copies, replacing any there were. The
  masking runs before the write, outside any transaction. Returns how
  many it kept.
  """
  def put(events), do: write(events).kept

  @doc """
  Masks `events` and keeps their copies, as `put/1` does, and says how it
  went: `:kept`, how many copies were written; `:failed`, the events whose
  copy the database would not take; `:retry`, the events whose copy was
  written but withholds a string for a reason in `retried/0`.

  A copy withheld for a reason in `retried/0` counts its tries
  (`max_tries/0`); only one short of the limit is named in `:retry`.

  The copies go in one insert. When the database refuses it, they go in
  again one at a time, so that one bad row costs only itself; after three
  refusals in a row with none taken the rest are given up as failed,
  since the database itself is the trouble then.
  """
  def write(events, opts \\ [])

  def write([], _opts), do: %{kept: 0, failed: [], retry: []}

  def write(events, opts) do
    # What inserts the rows, which a test replaces with one that refuses,
    # and the deadline of each scan (`make/2`'s `:timeout`).
    insert = Keyword.get(opts, :insert, &insert/1)
    make_opts = Keyword.take(opts, [:timeout])
    rows = events |> Enum.map(&make(&1, make_opts)) |> count_tries()

    failed =
      try do
        insert.(rows)
        MapSet.new()
      rescue
        _exception -> one_by_one(rows, insert, 0, MapSet.new())
      end

    key = &{&1.session_id, &1.seq}

    retry =
      for {event, row} <- Enum.zip(events, rows),
          row.withheld in @tried_again,
          not MapSet.member?(failed, key.(event)),
          do: event

    %{
      kept: length(rows) - MapSet.size(failed),
      failed: Enum.filter(events, &MapSet.member?(failed, key.(&1))),
      retry: retry
    }
  end

  # Each row withheld for a reason worth another try counts how many times
  # its copy has been made so under this version, for either reason: one
  # more than the copy it replaces.
  defp count_tries(rows) do
    if Enum.any?(rows, &(&1.withheld in @retried)) do
      before = withheld_before(Enum.filter(rows, &(&1.withheld in @retried)))

      Enum.map(rows, fn row ->
        if row.withheld in @retried do
          tries = tries(before[{row.session_id, row.seq}]) + 1
          %{row | withheld: if(tries == 1, do: row.withheld, else: "#{row.withheld}:#{tries}")}
        else
          row
        end
      end)
    else
      rows
    end
  end

  defp withheld_before(rows) do
    version = version()

    rows
    |> Enum.group_by(& &1.session_id, & &1.seq)
    |> Enum.flat_map(fn {session_id, seqs} ->
      from(m in Mask,
        where: m.session_id == ^session_id and m.seq in ^seqs and m.version == ^version,
        select: {{m.session_id, m.seq}, m.withheld}
      )
      |> Repo.all()
    end)
    |> Map.new()
  end

  # How many times a copy withheld as `withheld` was made for a reason in
  # `retried/0`, whichever it was each time. A copy that was not withheld
  # for one of them starts the count again.
  defp tries(nil), do: 0

  defp tries(withheld) do
    case String.split(withheld, ":") do
      [reason] when reason in @retried ->
        1

      [reason, count] when reason in @retried ->
        with {n, ""} <- Integer.parse(count), do: n, else: (_ -> 0)

      _other ->
        0
    end
  end

  defp insert(rows) do
    Repo.insert_all(Mask, rows,
      on_conflict:
        {:replace, [:version, :kind, :payload, :sender, :folded, :withheld, :inserted_at]},
      conflict_target: [:session_id, :seq]
    )
  end

  @give_up_after 3

  defp one_by_one([], _insert, _refused, failed), do: failed

  defp one_by_one([row | rest] = rows, insert, refused, failed) do
    if refused >= @give_up_after do
      Enum.reduce(rows, failed, &MapSet.put(&2, {&1.session_id, &1.seq}))
    else
      try do
        insert.([row])
        one_by_one(rest, insert, 0, failed)
      rescue
        _exception ->
          one_by_one(rest, insert, refused + 1, MapSet.put(failed, {row.session_id, row.seq}))
      end
    end
  end

  ## Sweeping

  @doc """
  Masks every event of Joseph's conversations that has no copy of the
  current version, newest conversation first and newest event first in
  each, `:batch` at a time (200). Returns how many it masked. Takes the
  `:timeout` of `make/2` too.
  """
  def sweep(opts \\ []) do
    batch = Keyword.get(opts, :batch, @batch)
    sweep_from(cursor(), batch, Keyword.take(opts, [:timeout]), 0)
  end

  defp sweep_from(cursor, batch, opts, count) do
    case step(cursor, batch, opts) do
      {:more, cursor, done, _failed} -> sweep_from(cursor, batch, opts, count + done)
      :done -> count
    end
  end

  @doc "Where a sweep begins: Joseph's conversations, newest first."
  def cursor do
    sessions =
      from(s in Session,
        where: s.kind == "coordinator",
        order_by: [desc: s.conversation, desc: s.created_at],
        select: s.id
      )
      |> Repo.all()

    %{sessions: sessions, below: nil}
  end

  @doc """
  One step of a sweep: masks up to `batch` events, as `{:more, cursor,
  count, failed}` with how many copies it kept and how many the database
  would not take, or `:done` when there are none left. Each conversation
  is read by `seq` down from where the last step stopped, so a sweep
  reads each event once, and a batch that fails is passed over, not read
  again. `opts` are `write/2`'s.
  """
  def step(cursor, batch, opts \\ [])

  def step(%{sessions: []}, _batch, _opts), do: :done

  def step(%{sessions: [session | rest], below: below} = cursor, batch, opts) do
    case unmasked(session, below, batch) do
      # A conversation with nothing left is a step of its own, so that a
      # step that fails is always at the conversation it could not read,
      # which `skip/1` then passes over.
      [] ->
        {:more, %{cursor | sessions: rest, below: nil}, 0, 0}

      events ->
        result = write(events, opts)
        {:more, %{cursor | below: List.last(events).seq}, result.kept, length(result.failed)}
    end
  end

  @doc """
  The cursor past the conversation a sweep is in, for a step that cannot
  read it: the sweep goes on with the next one, older, and a later sweep
  comes back to it.
  """
  def skip(%{sessions: [_session | rest]} = cursor), do: %{cursor | sessions: rest, below: nil}
  def skip(cursor), do: cursor

  # The newest `batch` events of a session below `below` that need a copy:
  # none, one of another version, or one withheld for a reason another
  # try may not repeat.
  defp unmasked(session_id, below, batch) do
    version = version()

    query =
      from(e in Event,
        left_join: m in Mask,
        on: m.session_id == e.session_id and m.seq == e.seq,
        where: e.session_id == ^session_id and e.type in ^@types,
        where: is_nil(m.seq) or m.version != ^version or m.withheld in ^@tried_again,
        order_by: [desc: e.seq],
        limit: ^batch
      )

    query = if below, do: where(query, [e], e.seq < ^below), else: query
    Repo.all(query)
  end

  ## Reading

  @doc """
  The current copies of the events numbered `seqs` in session
  `session_id`, as a map from `seq` to `Joseph.History.Mask`.
  """
  def for_seqs(_session_id, []), do: %{}

  def for_seqs(session_id, seqs) do
    version = version()

    from(m in Mask,
      where: m.session_id == ^session_id and m.seq in ^seqs and m.version == ^version
    )
    |> Repo.all()
    |> Map.new(&{&1.seq, &1})
  end

  @doc """
  `events`, all of one session, with each one's payload and sender
  replaced by its masked copy's, or, for one with no current copy, by
  `pending/0` with its other fields left out. What decides how an event
  is read (its type, and whether its sender is the user) is kept.
  """
  def swap([]), do: []

  def swap([%Event{session_id: session_id} | _] = events) do
    masks = for_seqs(session_id, Enum.map(events, & &1.seq))
    Enum.map(events, &swap_one(&1, masks[&1.seq]))
  end

  @doc "`event` with its payload and sender from `mask`, or pending when `mask` is nil."
  def swap_one(%Event{} = event, %Mask{} = mask),
    do: %Event{event | payload: mask.payload, sender: sender(event, mask.sender)}

  def swap_one(%Event{} = event, nil),
    do: %Event{event | payload: pending_payload(event), sender: sender(event, @pending)}

  # Whether an input is the user's decides how it reads, and "user" is no
  # secret.
  defp sender(%Event{sender: "user"}, _masked), do: "user"
  defp sender(_event, masked), do: masked

  defp pending_payload(%Event{} = event), do: blank_payload(event, @pending)

  # A payload with `text` in each field an agent reads of the event, and
  # nothing else.
  defp blank_payload(%Event{type: "input_queued", sender: "user"} = event, text) do
    case kind_of(event) do
      "reaction" -> %{"reaction" => %{}}
      _user -> %{"text" => text}
    end
  end

  defp blank_payload(%Event{type: "input_queued"}, text), do: %{"body" => text}
  defp blank_payload(%Event{type: "user_notified"}, text), do: %{"message" => text}
  defp blank_payload(%Event{type: "compact_failed"}, text), do: %{"reason" => text}
  defp blank_payload(%Event{}, _text), do: %{}
end
