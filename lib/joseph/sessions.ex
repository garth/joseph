defmodule Joseph.Sessions do
  @moduledoc """
  Sessions, their event logs and their input queues.

  Reads go straight to the database. Every write to an existing session goes
  through its `Joseph.Sessions.Server`, which is started on demand.

  The functions that change a session take a `meta` map with optional
  `:sender`, `:device`, `:reason` and `:idempotency_key`, all of which end
  up on the event that records the change. Repeating a send, cancel or
  archive returns the first result and writes nothing new.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.{Event, Input, Server, Session}

  @pubsub Joseph.PubSub
  @supervisor Joseph.Sessions.Supervisor
  @registry Joseph.Sessions.Registry

  ## Sessions

  @doc """
  Creates a session in status `queued`, writes its `session_created` event
  and starts its process.
  """
  def create_session(attrs) do
    changeset = Session.create_changeset(%Session{}, attrs)

    result =
      Repo.transaction(fn ->
        with {:ok, session} <- Repo.insert(changeset) do
          event =
            session.id
            |> Event.changeset(1, %{
              type: "session_created",
              sender: session.origin,
              payload:
                Map.take(session, [
                  :kind,
                  :name,
                  :harness,
                  :model,
                  :effort,
                  :workspace_id,
                  :parent_id,
                  :origin,
                  :priority,
                  :config_version
                ])
            })
            |> Repo.insert!()

          {session, event}
        else
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)

    with {:ok, {session, event}} <- result do
      broadcast(event)
      {:ok, _pid} = ensure_started(session.id)
      {:ok, session}
    end
  end

  def get_session(id), do: Repo.get(Session, id)

  @doc """
  Lists sessions, oldest first. Archived sessions are left out unless
  `include_archived: true` is given.

  Other options: `:kinds` and `:status` keep the sessions of those kinds
  and that status, and `attention: true` the ones that wait for someone
  (status `waiting_input`, or an `attention` set). `:id` keeps the one
  session with that ID, which tells whether a session is in a filtered
  list. `search: text` keeps the sessions where every word of the text is
  in the name, the workspace's repository or branch, or the name of a
  named workspace, whatever the case. `order: :newest` lists
  the newest first. `:limit` and `:offset` take one page of the list, which
  the database cuts out, so a long list is never read whole.
  """
  def list_sessions(opts \\ []) do
    query =
      case opts[:order] do
        :newest -> order_by(filtered(opts), [s], desc: s.created_at, desc: s.id)
        _oldest -> order_by(filtered(opts), [s], asc: s.created_at, asc: s.id)
      end

    query = if limit = opts[:limit], do: limit(query, ^limit), else: query
    query = if offset = opts[:offset], do: offset(query, ^offset), else: query

    Repo.all(query)
  end

  @doc """
  How many sessions `list_sessions/1` would list with the same options,
  leaving `:limit` and `:offset` aside.
  """
  def count_sessions(opts \\ []), do: Repo.aggregate(filtered(opts), :count)

  @doc """
  How many sessions `list_sessions/1` would list with the same options, by
  status and by whether they need looking at: a list of
  `{status, attention?, count}`.
  """
  def count_by_status(opts \\ []) do
    opts
    |> filtered()
    |> group_by([s], [s.status, fragment("? IS NOT NULL", s.attention)])
    |> select([s], {s.status, fragment("? IS NOT NULL", s.attention), count(s.id)})
    |> Repo.all()
    |> Enum.map(fn {status, attention, count} -> {status, attention in [true, 1], count} end)
  end

  defp filtered(opts) do
    query = from(s in Session)

    query =
      if opts[:include_archived], do: query, else: where(query, [s], s.status != "archived")

    query = if kinds = opts[:kinds], do: where(query, [s], s.kind in ^kinds), else: query
    query = if status = opts[:status], do: where(query, [s], s.status == ^status), else: query

    query = if id = opts[:id], do: where(query, [s], s.id == ^id), else: query

    query =
      if opts[:attention],
        do: where(query, [s], s.status == "waiting_input" or not is_nil(s.attention)),
        else: query

    opts[:search] |> search_terms() |> Enum.reduce(query, &search_term/2)
  end

  # The words of a search. Each has to be found in the session's name or in
  # what its card says of its workspace: the repository, the branch or the
  # name of a named workspace. Case does not matter (SQLite's LIKE folds
  # ASCII), and `%`, `_` and `\` in the text are plain characters.
  defp search_terms(text) when is_binary(text), do: String.split(text)
  defp search_terms(_none), do: []

  defp search_term(term, query) do
    pattern = "%" <> escape_like(term) <> "%"
    named = "workspaces/" <> pattern

    workspaces =
      from w in Joseph.Workspaces.Workspace,
        where:
          fragment("? LIKE ? ESCAPE '\\'", w.repo, ^pattern) or
            fragment("? LIKE ? ESCAPE '\\'", w.branch, ^pattern) or
            (w.type == "named" and fragment("? LIKE ? ESCAPE '\\'", w.vault_path, ^named)),
        select: w.id

    where(
      query,
      [s],
      fragment("? LIKE ? ESCAPE '\\'", s.name, ^pattern) or
        s.workspace_id in subquery(workspaces)
    )
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  @doc "Joseph's session that is in use, or `nil` if there is none."
  def coordinator do
    Repo.one(
      from s in Session,
        where: s.kind == "coordinator" and s.status not in ^Session.closed_statuses(),
        order_by: [asc: s.created_at, asc: s.id],
        limit: 1
    )
  end

  @doc """
  Starts a queued session's agent through its harness adapter. The oldest
  queued input goes to the agent as its brief. Starting a session that has
  already started changes nothing.

  A launch that fails leaves the session `failed`, with a `harness_error`
  event, and still returns `{:ok, session}`.
  """
  def start(session_id, meta \\ %{}), do: call(session_id, {:start, meta})

  @doc """
  Records a signal from a session's harness: `ready`, `turn_started`,
  `turn_ended` or `notification`. A signal that does not apply to the
  session's current status is ignored.
  """
  def signal(session_id, event, data \\ nil), do: call(session_id, {:signal, event, data})

  @doc """
  Asks whether the session's agent may do what `request` describes, and
  waits for the decision. A harness calls this when its agent reaches a
  permission prompt; `request` is what the harness says about it, such as
  the tool's name and input.

  The request is written to the log as a `permission_requested` event,
  whose number identifies it, and a running session becomes
  `waiting_input` until it is decided.

  Returns `{:ok, %{behavior: "allow"}}` or
  `{:ok, %{behavior: "deny", message: message}}` once `answer_permission/4`
  is called. Returns `{:error, :expired}` when nobody decides before the
  agent's turn ends, the session is stopped or the time allowed
  (`config :joseph, :permission_timeout`, a day by default) runs out.
  """
  def request_permission(session_id, request) when is_map(request) do
    call(session_id, {:request_permission, request}, :infinity)
  catch
    # The session's process went away while the request was open. When it
    # starts again it marks the request as expired.
    :exit, _reason -> {:error, :expired}
  end

  @doc """
  Decides open permission request `request` with `:allow` or
  `{:deny, message}`. `meta` may carry the `:sender` and `:device` that
  decided. Returns `{:error, :not_pending}` for a request that is unknown
  or already closed, so a repeated answer changes nothing.
  """
  def answer_permission(session_id, request, decision, meta \\ %{})

  def answer_permission(session_id, request, :allow, meta) do
    call(session_id, {:answer_permission, request, %{behavior: "allow"}, meta})
  end

  def answer_permission(session_id, request, {:deny, message}, meta) when is_binary(message) do
    call(session_id, {:answer_permission, request, %{behavior: "deny", message: message}, meta})
  end

  @doc "The `permission_requested` events that are waiting for a decision."
  def pending_permissions(session_id) do
    case call(session_id, :pending_permissions) do
      requests when is_list(requests) ->
        Repo.all(
          from e in Event,
            where: e.session_id == ^session_id and e.seq in ^requests,
            order_by: e.seq
        )

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Moves a session to `status` if the transition is allowed.

  A move to `completed` is refused with `{:error, {:unread_input, inputs}}`
  while the session has inputs that are `queued` or `sent`. Those inputs
  are returned for the caller to show to the agent and become `delivered`,
  so the next attempt succeeds unless more have arrived.
  """
  def set_status(session_id, status, meta \\ %{}) do
    call(session_id, {:set_status, status, meta})
  end

  @doc """
  Records `url` as the session's pull request, with a `pr_recorded` event.
  Nothing is written when the session already has that address.
  """
  def set_pr_url(session_id, url, meta \\ %{}) when is_binary(url) do
    call(session_id, {:set_pr_url, url, meta})
  end

  @doc """
  Asks the session's harness what its agent runs with and records what has
  changed, with a `settings_in_use` event. Returns `{:ok, session}`.
  """
  def refresh_in_use(session_id), do: call(session_id, :refresh_in_use)

  @doc """
  Fills in the model and effort of closed sessions that never had them
  recorded, where the harness can still tell, which for Claude Code is for
  as long as it keeps the transcript. Runs once when the application
  boots. A session the harness knows nothing about is left alone and
  costs one look. Returns how many sessions were filled in.
  """
  def backfill_in_use do
    closed = Session.closed_statuses()

    Repo.all(
      from s in Session,
        where:
          s.status in ^closed and not is_nil(s.harness) and not is_nil(s.native_session_id) and
            (is_nil(s.model_in_use) or is_nil(s.effort_in_use))
    )
    |> Enum.count(fn session ->
      found = Joseph.Harness.in_use(session, %{})

      new? =
        Enum.any?([model: :model_in_use, effort: :effort_in_use], fn {key, field} ->
          found[key] != nil and found[key] != Map.fetch!(session, field)
        end)

      new? and match?({:ok, _session}, refresh_in_use(session.id))
    end)
  end

  @doc "Cancels a session and every input still in its queue."
  def cancel(session_id, meta \\ %{}), do: call(session_id, {:cancel, meta})

  @doc """
  Asks the session's agent to compact its conversation in its harness,
  keeping a summary in place of the history (see
  `Joseph.Harness.compact/2`). An agent in the middle of a turn compacts
  when the turn ends, before its next input. `meta` takes `:sender`,
  `:device`, `:idempotency_key` and `:instructions`, what the summary
  should keep.

  Returns `{:ok, phase}`: `:sent` once the command has been typed in,
  `:queued` while it waits for the turn to end, and for a request made
  while one is under way, that one's phase (`:queued`, `:sent` or
  `:started`). A request repeated with its idempotency key is answered
  the same way from the first, or with `{:ok, :ended}` once that is over,
  and asks for nothing new. Errors: `{:error, :not_supported}` for a
  harness that cannot compact, `{:error, :old_hooks}` for an agent
  launched before the server could follow a compaction (see
  `hooks_version/1`), `{:error, {:closed, status}}` for a session that
  has ended, and `{:error, {:harness, reason}}` when the command could
  not be typed, in which case the request has already failed.

  The log gets `compact_requested`, then `compact_sent` when the command
  is typed (once at most), `compact_started` when the harness says it
  has begun, and `compacted` or `compact_failed`. Every one of them after
  the first names the request (its `seq`) in `request`. A compaction
  leaves the session's status alone. While one is under way no input is
  delivered, and each phase has a deadline: `config :joseph,
  :compact_timeout` (ten minutes) for the turn to end and for the
  compaction to finish, and `:compact_confirm_after` (20 seconds) for the
  harness to say it began.
  """
  def compact(session_id, meta \\ %{}), do: call(session_id, {:compact, meta})

  @compact_events ~w(compact_requested compact_sent compact_started compacted compact_failed)

  @doc """
  Where the session's latest compaction request stands, from its log, or
  `nil` when none is under way. A map with `request` (the
  `compact_requested` event), `phase` (`:queued` while it waits for the
  agent, `:sent` once the command has been typed, `:started` once the
  harness has said it began), `sent_at` and `started_at` (when those
  happened, or `nil`) and `turn` (the harness's name for the turn it
  compacts in, or `nil`).

  Only events that name the request count, so a compaction the harness
  made of its own accord does not end one that was asked for, and events
  this server did not write are passed over.
  """
  def compact_state(session_id) do
    requested =
      Repo.one(
        from e in Event,
          where: e.session_id == ^session_id and e.type == "compact_requested",
          order_by: [desc: e.seq],
          limit: 1
      )

    with %Event{seq: seq} <- requested do
      events =
        Repo.all(
          from e in Event,
            where: e.session_id == ^session_id and e.type in @compact_events and e.seq > ^seq,
            order_by: e.seq
        )
        |> Enum.filter(&match?(%{"request" => ^seq}, &1.payload))

      first = fn type -> Enum.find(events, &(&1.type == type)) end
      sent = first.("compact_sent")
      started = first.("compact_started")

      cond do
        Enum.any?(events, &(&1.type in ["compacted", "compact_failed"])) ->
          nil

        true ->
          %{
            request: requested,
            phase:
              cond do
                started -> :started
                sent -> :sent
                true -> :queued
              end,
            sent_at: sent && sent.inserted_at,
            started_at: started && started.inserted_at,
            turn: started && compact_turn(started.payload)
          }
      end
    end
  end

  defp compact_turn(%{"turn" => turn}) when is_binary(turn), do: turn
  defp compact_turn(_payload), do: nil

  @doc """
  The version of the hooks the session's agent was last launched or
  resumed with (`Joseph.Harness.hooks_version/0`), from its log. `0` for
  an agent launched before the server wrote it down.
  """
  def hooks_version(session_id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id and e.type in ["harness_started", "harness_resumed"],
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
    )
    |> case do
      %{"hooks" => version} when is_integer(version) -> version
      _ -> 0
    end
  end

  @doc "Archives a completed, failed or cancelled session."
  def archive(session_id, meta \\ %{}), do: call(session_id, {:archive, meta})

  ## Events

  @doc """
  Appends an event to a session's log. `attrs` takes `:type`, `:sender`,
  `:device`, `:chain_id`, `:hop` and `:payload`.
  """
  def append_event(session_id, attrs), do: call(session_id, {:append_event, attrs})

  @doc """
  Lists a session's events in order. Options: `:after_seq` (default 0) and
  `:limit`.
  """
  def list_events(session_id, opts \\ []) do
    after_seq = Keyword.get(opts, :after_seq, 0)

    query =
      from e in Event,
        where: e.session_id == ^session_id and e.seq > ^after_seq,
        order_by: e.seq

    query = if limit = opts[:limit], do: limit(query, ^limit), else: query
    Repo.all(query)
  end

  @doc "Event number `seq` of a session, or `nil`."
  def get_event(session_id, seq) when is_integer(seq) do
    Repo.get_by(Event, session_id: session_id, seq: seq)
  end

  @doc "The last `count` events of a session, oldest first."
  def recent_events(session_id, count) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^session_id,
        order_by: [desc: e.seq],
        limit: ^count
    )
    |> Enum.reverse()
  end

  @doc """
  The latest `progress` event of each of the sessions `session_ids` that
  has one, as a map from session ID to event, read in one query.
  """
  def latest_progress([]), do: %{}

  def latest_progress(session_ids) when is_list(session_ids) do
    latest =
      from e in Event,
        where: e.type == "progress" and e.session_id in ^session_ids,
        group_by: e.session_id,
        select: %{session_id: e.session_id, seq: max(e.seq)}

    Repo.all(
      from e in Event,
        join: l in subquery(latest),
        on: e.session_id == l.session_id and e.seq == l.seq
    )
    |> Map.new(&{&1.session_id, &1})
  end

  @doc """
  When each of the sessions `session_ids` last went to `running`, as a map
  from session ID to time, read in one query. For a session in a turn it
  is when the turn began.
  """
  def turns_began([]), do: %{}

  def turns_began(session_ids) when is_list(session_ids) do
    latest =
      from e in Event,
        where:
          e.type == "status_changed" and e.session_id in ^session_ids and
            fragment("json_extract(?, '$.to')", e.payload) == "running",
        group_by: e.session_id,
        select: %{session_id: e.session_id, seq: max(e.seq)}

    Repo.all(
      from e in Event,
        join: l in subquery(latest),
        on: e.session_id == l.session_id and e.seq == l.seq,
        select: {e.session_id, e.inserted_at}
    )
    |> Map.new()
  end

  @doc "When the session's last event was written, or `nil` for a session with none."
  def last_event_at(session_id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id,
        order_by: [desc: e.seq],
        limit: 1,
        select: e.inserted_at
    )
  end

  @doc """
  Subscribes the calling process to a session and returns the events after
  `after_seq`, so a reconnecting client passes the last number it saw.

  New events arrive as `{:session_event, %Event{}}`. An event written while
  this call runs can appear both in the returned list and as a message, so
  the caller should drop any event whose `seq` is not above the last one it
  handled.
  """
  def subscribe(session_id, after_seq \\ 0) do
    :ok = Phoenix.PubSub.subscribe(@pubsub, topic(session_id))
    {:ok, list_events(session_id, after_seq: after_seq)}
  end

  def unsubscribe(session_id), do: Phoenix.PubSub.unsubscribe(@pubsub, topic(session_id))

  @doc """
  Subscribes the calling process to the events of every session, which
  arrive as `{:session_event, %Event{}}`.
  """
  def subscribe_all, do: Phoenix.PubSub.subscribe(@pubsub, "sessions")

  @doc false
  def broadcast(%Event{} = event) do
    Phoenix.PubSub.broadcast(@pubsub, topic(event.session_id), {:session_event, event})
    Phoenix.PubSub.broadcast(@pubsub, "sessions", {:session_event, event})
  end

  @doc """
  The `permission_requested` events, of every session or of one, that
  nobody has decided and that have not expired. Read from the log, so it
  does not disturb the sessions' processes.
  """
  def open_permissions(session_id \\ nil) do
    types = ["permission_requested", "permission_answered", "permission_expired"]

    query =
      from e in Event,
        join: s in Session,
        on: s.id == e.session_id,
        where: e.type in ^types and s.status not in ^Session.closed_statuses(),
        order_by: [e.inserted_at, e.session_id, e.seq]

    query = if session_id, do: where(query, [e], e.session_id == ^session_id), else: query
    events = Repo.all(query)

    closed =
      for %{type: type} = event <- events,
          type != "permission_requested",
          into: MapSet.new(),
          do: {event.session_id, event.payload["request"]}

    for %{type: "permission_requested"} = event <- events,
        not MapSet.member?(closed, {event.session_id, event.seq}),
        do: event
  end

  ## Inputs

  @doc """
  Queues input for a session. `attrs` takes `:body`, `:sender`, `:device`,
  `:idempotency_key`, `:chain_id` and `:hop`, and `:attachments`, the
  files that go with it (`Joseph.Attachments.Attachment` structs).

  The body the agent is given is the one `Joseph.Attachments.prepare/1`
  makes: the text, with anything in it that imitates a list of attachments
  taken out, and then the server's own list of the attachments, if there
  are any. The `input_queued` event keeps the text as it was written, as
  `text`, when the two differ, and the attachments.

  Returns the input as it stands once the session has done what it can
  with it. Its `state` is `delivered` if the session was `idle` or
  `waiting_input`, `sent` if the agent is in the middle of a turn and its
  harness could give it the input there, and otherwise `queued` until the
  turn ends or the agent can take it. Sessions that are completed, failed,
  cancelled or archived refuse input.

  An input that is accepted is not dropped. A session cannot complete
  while it has input its agent may not have read (see `set_status/3`),
  and one that fails or is cancelled with such input reports it upstream
  (`Joseph.Tasks.report_undelivered/4`).
  """
  def send_input(session_id, attrs),
    do: call(session_id, {:send_input, Joseph.Attachments.prepare(attrs)})

  @doc "Cancels an input that has not been delivered yet."
  def cancel_input(session_id, input_seq, meta \\ %{}) do
    call(session_id, {:cancel_input, input_seq, meta})
  end

  @doc "Lists a session's inputs in arrival order, optionally only those in `:state`."
  def list_inputs(session_id, opts \\ []) do
    query = from i in Input, where: i.session_id == ^session_id, order_by: i.seq
    query = if state = opts[:state], do: where(query, [i], i.state == ^state), else: query
    Repo.all(query)
  end

  ## Processes

  @doc "Starts the session's process unless it is already running."
  def ensure_started(session_id) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(@supervisor, {Server, session_id}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, {:shutdown, :not_found}} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Starts a process for every session that is not completed, failed,
  cancelled or archived. Runs once when the application boots.
  """
  def resume_active do
    closed = Session.closed_statuses()

    Repo.all(from s in Session, where: s.status not in ^closed, select: s.id)
    |> Enum.each(&ensure_started/1)
  end

  # A process that has just died can still be in the registry for a moment.
  # `:noproc` means the message was never delivered, so trying again is safe.
  defp call(session_id, message, timeout \\ 5_000, attempts \\ 5) do
    with {:ok, _pid} <- ensure_started(session_id) do
      try do
        GenServer.call(Server.via(session_id), message, timeout)
      catch
        :exit, {:noproc, _} when attempts > 1 ->
          Process.sleep(10)
          call(session_id, message, timeout, attempts - 1)
      end
    end
  end

  defp topic(session_id), do: "session:" <> session_id
end
