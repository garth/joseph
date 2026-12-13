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
  one as soon as it is written, and sweeps for those with none, or one
  made under another `version/0`, at boot and every hour. `sweep/1` does
  the same at once, as tests and the backfill do.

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

  # Bumped by hand when `project/1` changes what a copy holds, so that
  # every copy is made again.
  @projection 1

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
  (`Joseph.Secrets.version/0`) and the projection's.
  """
  def version, do: Secrets.version() <> "." <> Integer.to_string(@projection)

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
      withheld: reasons |> Enum.reverse() |> List.first(),
      inserted_at: DateTime.utc_now()
    }
  end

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
  def put([]), do: 0

  def put(events) do
    rows = Enum.map(events, &make/1)

    {count, _} =
      Repo.insert_all(Mask, rows,
        on_conflict:
          {:replace, [:version, :kind, :payload, :sender, :folded, :withheld, :inserted_at]},
        conflict_target: [:session_id, :seq]
      )

    count
  end

  ## Sweeping

  @doc """
  Masks every event of Joseph's conversations that has no copy of the
  current version, newest conversation first and newest event first in
  each, `:batch` at a time (200). Returns how many it masked.
  """
  def sweep(opts \\ []) do
    batch = Keyword.get(opts, :batch, @batch)
    sweep_from(cursor(), batch, 0)
  end

  defp sweep_from(cursor, batch, count) do
    case step(cursor, batch) do
      {:more, cursor, done} -> sweep_from(cursor, batch, count + done)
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
  count}`, or `:done` when there are none left. Each conversation is read
  by `seq` down from where the last step stopped, so a sweep reads each
  event once.
  """
  def step(%{sessions: []}, _batch), do: :done

  def step(%{sessions: [session | rest], below: below} = cursor, batch) do
    case unmasked(session, below, batch) do
      [] ->
        step(%{cursor | sessions: rest, below: nil}, batch)

      events ->
        count = put(events)
        {:more, %{cursor | below: List.last(events).seq}, count}
    end
  end

  # The newest `batch` events of a session below `below` that need a copy.
  defp unmasked(session_id, below, batch) do
    version = version()

    query =
      from(e in Event,
        left_join: m in Mask,
        on: m.session_id == e.session_id and m.seq == e.seq,
        where: e.session_id == ^session_id and e.type in ^@types,
        where: is_nil(m.seq) or m.version != ^version,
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

  defp pending_payload(%Event{type: "input_queued", sender: "user", payload: payload}) do
    case payload["reaction"] do
      %{} -> %{"reaction" => %{}}
      _ -> %{"text" => @pending}
    end
  end

  defp pending_payload(%Event{type: "input_queued"}), do: %{"body" => @pending}
  defp pending_payload(%Event{type: "user_notified"}), do: %{"message" => @pending}
  defp pending_payload(%Event{type: "compact_failed"}), do: %{"reason" => @pending}
  defp pending_payload(%Event{}), do: %{}
end
