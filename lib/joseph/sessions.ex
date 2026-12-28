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
  require Logger

  alias Joseph.Repo
  alias Joseph.Sessions.{CrashBudget, Event, Input, Server, Session}

  @pubsub Joseph.PubSub
  @supervisor Joseph.Sessions.Supervisor
  @registry Joseph.Sessions.Registry
  # Longer than the ten seconds an adapter waits for a launch to run.
  @start_timeout 30_000
  # The states of an input that the agent did not get, or is not known to
  # have got, and that nothing more is done about.
  @lost ~w(cancelled dropped undelivered)

  ## Sessions

  @doc """
  Creates a session in status `queued`, writes its `session_created` event
  and starts its process.

  There is one conversation of Joseph's in use at a time: a session of
  kind `coordinator` is refused with `{:error, {:coordinator_in_use,
  session}}` while another is open. The check and the insert are one
  immediate transaction, so two callers that both found none in use
  cannot both create one.
  """
  def create_session(attrs) do
    changeset = Session.create_changeset(%Session{}, attrs)

    result =
      Repo.transaction(fn ->
        with :ok <- none_in_use(changeset),
             {:ok, session} <- changeset |> numbered() |> Repo.insert() do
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
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {session, event}} <- result do
      broadcast(event)
      {:ok, _pid} = ensure_started(session.id)
      {:ok, session}
    end
  end

  defp none_in_use(changeset) do
    with "coordinator" <- Ecto.Changeset.get_field(changeset, :kind),
         %Session{} = open <- open_coordinators_query() |> limit(1) |> Repo.one() do
      {:error, {:coordinator_in_use, open}}
    else
      _ -> :ok
    end
  end

  # Joseph's conversations are numbered in the order they were created,
  # and a caller's reach in the history is cut off by that number
  # (`Joseph.History`). The transaction is immediate, so no other session
  # is created between the read and the insert. The number is not a time,
  # so a clock set back changes neither it nor `created_at`, which stays
  # what the clock read.
  defp numbered(changeset) do
    if Ecto.Changeset.get_field(changeset, :kind) == "coordinator" do
      last = Repo.one(from s in Session, select: max(s.conversation))
      Ecto.Changeset.put_change(changeset, :conversation, (last || 0) + 1)
    else
      changeset
    end
  end

  def get_session(id), do: Repo.get(Session, id)

  @doc """
  The question the session asked (`request_input`) and is still waiting
  to have answered: its last `input_requested` event, when the session is
  `waiting_input` and has not gone back to `running` since. `nil` when
  there is none, such as for a session that waits only for a permission
  request.
  """
  def open_question(%Session{id: id, status: "waiting_input"}) do
    asked =
      Repo.one(
        from e in Event,
          where: e.session_id == ^id and e.type == "input_requested",
          order_by: [desc: e.seq],
          limit: 1
      )

    # Only the events since the question are read, however long the log is.
    resumed? =
      asked != nil and
        Repo.exists?(
          from e in Event,
            where:
              e.session_id == ^id and e.seq > ^asked.seq and e.type == "status_changed" and
                fragment("json_extract(?, '$.to')", e.payload) == "running"
        )

    if asked && not resumed?, do: asked
  end

  def open_question(%Session{}), do: nil

  @doc """
  Lists sessions, oldest first. Archived sessions are left out unless
  `include_archived: true` is given.

  Other options: `:kinds` and `:status` keep the sessions of those kinds
  and that status, and `attention: true` the ones that wait for someone
  (status `waiting_input`, or an `attention` set), of which
  `attention: :look` keeps those that need looking at whatever their
  status. `:id` keeps the one
  session with that ID, which tells whether a session is in a filtered
  list. `search: text` keeps the sessions where every word of the text is
  in the name, the workspace's repository or branch, or the name of a
  named workspace, whatever the case. `newer_than: session` keeps the
  sessions that the order given lists before it, so that counting them
  says where it stands. `order: :newest` lists
  the newest first, and `order: :grouped` the queued ones, then the active, the paused, the
  finished and the archived (see `group/1`), each group newest first. `groups:` keeps the sessions of
  the groups given. `:limit` and `:offset` take one page of the list, which
  the database cuts out, so a long list is never read whole.
  """
  def list_sessions(opts \\ []) do
    query =
      case opts[:order] do
        :newest ->
          order_by(filtered(opts), [s], desc: s.created_at, desc: s.id)

        :grouped ->
          order_by(
            filtered(opts),
            ^[asc: group_rank_sql(), desc: dynamic([s], s.created_at), desc: dynamic([s], s.id)]
          )

        _oldest ->
          order_by(filtered(opts), [s], asc: s.created_at, asc: s.id)
      end

    query = if limit = opts[:limit], do: limit(query, ^limit), else: query
    query = if offset = opts[:offset], do: offset(query, ^offset), else: query

    Repo.all(query)
  end

  @groups [:queued, :active, :paused, :finished, :archived]

  @doc """
  The groups the task list is divided into, in the order it lists them.
  """
  def groups, do: @groups

  @doc """
  The group a session is in when the list is grouped by status:

    * `:queued`, waiting for a place to start
    * `:active`, starting or running
    * `:paused`, waiting for input, idle, or with an `attention` set: it
      waits for someone
    * `:finished`, completed, failed or cancelled
    * `:archived`, archived: the last group
  """
  def group(%Session{} = session), do: Enum.at(@groups, group_rank(session))

  defp group_rank(%Session{status: status, attention: attention}),
    do: group_rank(status, not is_nil(attention))

  defp group_rank("archived", _attention?), do: 4
  defp group_rank(status, _attention?) when status in ~w(completed failed cancelled), do: 3
  defp group_rank(status, _attention?) when status in ~w(waiting_input idle), do: 2
  defp group_rank(_status, true), do: 2
  defp group_rank("queued", _attention?), do: 0
  defp group_rank(_status, _attention?), do: 1

  # The same ranking in SQL, for ordering a list of any length. Keep it in
  # step with `group_rank/2`.
  defp group_rank_sql do
    dynamic(
      [s],
      fragment(
        "CASE WHEN ? = 'archived' THEN 4 WHEN ? IN ('completed','failed','cancelled') THEN 3 WHEN ? IN ('waiting_input','idle') OR ? IS NOT NULL THEN 2 WHEN ? = 'queued' THEN 0 ELSE 1 END",
        s.status,
        s.status,
        s.status,
        s.attention,
        s.status
      )
    )
  end

  @doc """
  How many sessions each group holds, as a map of every group to its count,
  for the options `list_sessions/1` takes (the `:groups` option aside).
  """
  def group_counts(opts \\ []) do
    # Grouped by whether an attention is set, as `group_rank_sql/0` ranks
    # them, which is not quite whether they need looking at.
    opts
    |> Keyword.delete(:groups)
    |> filtered()
    |> group_by([s], [s.status, is_nil(s.attention)])
    |> select([s], {s.status, not is_nil(s.attention), count(s.id)})
    |> Repo.all()
    |> Enum.map(fn {status, attention, count} -> {status, attention in [true, 1], count} end)
    |> Enum.reduce(Map.new(@groups, &{&1, 0}), fn {status, attention?, count}, acc ->
      Map.update!(acc, Enum.at(@groups, group_rank(status, attention?)), &(&1 + count))
    end)
  end

  @doc """
  How many sessions `list_sessions/1` would list with the same options,
  leaving `:limit` and `:offset` aside.
  """
  def count_sessions(opts \\ []), do: Repo.aggregate(filtered(opts), :count)

  @doc """
  How many sessions `list_sessions/1` would list with the same options, by
  status and by whether they need looking at: a list of
  `{status, attention?, count}`. A task that waits for its peer's reply
  (`attention: awaiting_peer`), or for something else that is not a person
  (`waiting`), does not need looking at; one with a chain
  of messages paused on an open link (`Joseph.Messages`), which holds the
  link's messages until Joseph decides, does.
  """
  @needs_look "((? IS NOT NULL AND ? NOT IN ('awaiting_peer', 'waiting')) OR EXISTS (SELECT 1 FROM message_chains AS c JOIN session_links AS l ON l.id = c.link_id WHERE c.status = 'paused' AND l.ended_at IS NULL AND ? IN (l.a_id, l.b_id)))"
  def count_by_status(opts \\ []) do
    opts
    |> filtered()
    |> group_by([s], [s.status, fragment(@needs_look, s.attention, s.attention, s.id)])
    |> select(
      [s],
      {s.status, fragment(@needs_look, s.attention, s.attention, s.id), count(s.id)}
    )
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

    # Only the sessions in these groups (see `group/1`).
    query =
      case opts[:groups] do
        nil ->
          query

        groups ->
          ranks = for group <- groups, do: Enum.find_index(@groups, &(&1 == group))
          where(query, ^dynamic(^group_rank_sql() in ^ranks))
      end

    # The sessions that `order: :newest` lists before this one.
    query =
      case opts[:newer_than] do
        %Session{created_at: at, id: id} = session ->
          if opts[:order] == :grouped do
            rank = group_rank(session)

            where(
              query,
              ^dynamic(
                [s],
                ^group_rank_sql() < ^rank or
                  (^group_rank_sql() == ^rank and
                     (s.created_at > ^at or (s.created_at == ^at and s.id > ^id)))
              )
            )
          else
            where(query, [s], s.created_at > ^at or (s.created_at == ^at and s.id > ^id))
          end

        _none ->
          query
      end

    # Not yet finished: active, queued or paused.
    query =
      if opts[:unfinished], do: where(query, ^dynamic(^group_rank_sql() < 3)), else: query

    query =
      case opts[:attention] do
        :look ->
          where(query, [s], fragment(@needs_look, s.attention, s.attention, s.id))

        true ->
          where(
            query,
            [s],
            s.status == "waiting_input" or
              fragment(@needs_look, s.attention, s.attention, s.id)
          )

        _none ->
          query
      end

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

  @doc """
  Joseph's session that is in use, or `nil` if there is none: the newest
  conversation, while it is open.

  Only the newest can be in use. An older release could leave two open,
  and `Joseph.Coordinator.ensure_started/0` ends every one but the
  newest; one that cannot be ended then stays open beside it, and when
  the newest ends it must not pass for the one in use, since its agent
  still holds a token. A conversation is never in use again once a newer
  one has begun, so a leftover never is.
  """
  def coordinator do
    from(s in Session,
      where: s.kind == "coordinator" and not is_nil(s.conversation),
      order_by: [desc: s.conversation],
      limit: 1
    )
    |> Repo.one()
    |> case do
      %Session{} = session -> if Session.closed?(session), do: nil, else: session
      nil -> nil
    end
  end

  @doc """
  Joseph's open sessions, oldest first. The newest of all is the one in
  use (`coordinator/0`). There is one at most, since `create_session/1`
  refuses a second, unless an older release left more: two starts at once
  could make two.
  """
  def open_coordinators, do: Repo.all(open_coordinators_query())

  defp open_coordinators_query do
    from s in Session,
      where: s.kind == "coordinator" and s.status not in ^Session.closed_statuses(),
      order_by: [asc: s.conversation, asc: s.created_at, asc: s.id]
  end

  @doc """
  Starts a queued session's agent through its harness adapter. The oldest
  queued input goes to the agent as its brief. Starting a session that has
  already started changes nothing.

  A launch that fails leaves the session `failed`, with a `harness_error`
  event, and still returns `{:ok, session}`. The caller waits longer than
  for other calls, since an adapter gives a launch ten seconds to show
  that it ran (`Joseph.Harness.Tmux.start/3`).
  """
  def start(session_id, meta \\ %{}), do: call(session_id, {:start, meta}, @start_timeout)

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
    # starts again it marks the request as expired, unless it was for the
    # screen.
    :exit, _reason -> {:error, :expired}
  end

  @doc """
  Decides open permission request `request` with `:allow` or
  `{:deny, message}`. `meta` may carry the `:sender` and `:device` that
  decided. Returns `{:error, :not_pending}` for a request that is unknown
  or already closed, so a repeated answer changes nothing.

  A request for a prompt on the agent's screen (`"screen" => true`) is
  answered only once the answer has been typed there. When the prompt is
  no longer on the screen the request is closed as expired and
  `{:error, :prompt_gone}` comes back; when it could not be typed for
  another reason the request stays open and `{:error, {:not_delivered,
  reason}}` comes back. Such a request also stays open across a restart
  of the server, and one nobody decides in time is refused on the screen.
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
  are returned for the caller to show to the agent. Once it has, it calls
  `refusal_sent/3`, and the next attempt succeeds unless more have arrived.
  Until then every attempt is refused with them.

  `before`, a function, runs in the session's process once the move is
  sure to be allowed and just before it is made, for work that must
  happen only with it, such as the widget requests of `complete_task`
  (`Joseph.Widgets.Requests.commit_all/2`). It returns `{:ok, events}`,
  which are written with the change of status, or `{:error, reason,
  events}`, when the events are written alone, the status stays as it was
  and the answer is `{:error, reason}`.
  """
  def set_status(session_id, status, meta \\ %{}, before \\ nil)

  def set_status(session_id, status, meta, nil), do: call(session_id, {:set_status, status, meta})

  def set_status(session_id, status, meta, before) when is_function(before, 0),
    do: call(session_id, {:set_status, status, meta, before}, 15_000)

  @doc """
  Moves a session to `completed` or `failed` as `set_status/4` does, and in
  the same transaction writes the event that says so and what is then owed
  about it (`Joseph.Tasks.Endings`): a report upstream with the same
  payload, and its artefacts. `ending` has the event's `:type`, `:sender`
  and `:payload`, the `:artefacts` and `:before`, a function or `nil`.

  The caller has the rest seen to with `Joseph.Tasks.Endings.settle/2`. It
  waits longer than most calls do, since an agent whose completion got no
  answer can only try again.
  """
  def finish(session_id, status, meta, ending) when status in ["completed", "failed"],
    do: call(session_id, {:set_status, status, meta, ending.before, ending}, 30_000)

  @doc """
  Says that the agent has been sent the inputs `seqs` with the refusal of
  its completion (`set_status/4`). Those still outstanding become
  `delivered`, with a `completion_refused` event.
  """
  def refusal_sent(session_id, seqs, meta \\ %{}) when is_list(seqs),
    do: call(session_id, {:refusal_sent, seqs, meta})

  @doc """
  Stops the agent of a session that has closed, because its last turn has
  ended. Nothing else is recorded, and nothing happens to a session that is
  open or archived. This is all that a token can do once its time is up
  (`Joseph.MCP`).
  """
  def last_turn_ended(session_id), do: call(session_id, :last_turn_ended)

  @doc """
  Records what came of copying the artefacts of a closed task
  (`Joseph.Artefacts.copy/3`), all in one transaction: the `:rows` with an
  `artefacts_stored` event, the ones `:given_up` in that event and in the
  report the task still owes, and the ones `:left` as what is still owed.
  `:owed` is what was owed when the copying began. Nothing is written when
  that has been dealt with already (`{:ok, []}`) or is no longer what is
  owed (`{:error, :changed}`). Returns `{:ok, rows}`.
  """
  def artefacts_stored(session_id, %{owed: _, rows: _, given_up: _, left: _} = outcome),
    do: call(session_id, {:artefacts_stored, outcome}, 15_000)

  @doc """
  Has Joseph's conversation in use take over the reports that ended
  conversations never read (`Joseph.Tasks.Handover`): each is queued once,
  in order. Returns `:ok`; `{:error, :nobody_upstream}` when `session_id`
  cannot take them, since it has ended or is not the one in use; or
  `{:error, problem}`, in words for the log, when they could
  not be queued. Whatever was not taken is still owed.
  """
  def take_over_reports(session_id), do: call(session_id, :take_over_reports, 15_000)

  @doc """
  Whether `sender` has ever queued an input under `key`, in any session, or
  in any of the kind given as `:kind`.
  """
  def sent?(sender, key, opts \\ []) do
    query = from i in Input, where: i.sender == ^sender and i.idempotency_key == ^key

    query =
      if kind = opts[:kind],
        do:
          from(i in query, join: s in Session, on: s.id == i.session_id, where: s.kind == ^kind),
        else: query

    Repo.exists?(query)
  end

  @doc """
  Records `url` as the session's pull request, with a `pr_recorded` event.
  Nothing is written when the session already has that address, and
  nothing at all once it has closed: `{:error, {:closed, status}}`.
  """
  def set_pr_url(session_id, url, meta \\ %{}) when is_binary(url) do
    call(session_id, {:set_pr_url, url, meta})
  end

  @doc """
  Marks the archived session's files as gone (`files_removed_at`), with a
  `files_removed` event when `event?`, both in one transaction, so that a
  stop between the two cannot leave one without the other. Only the
  archive whose `archived_at` is given is marked: a session unarchived, or
  archived again, since is left as it is. Returns whether this call marked
  them; `false` when they were marked already or the archive has changed.
  """
  def files_removed(session_id, archived_at, event?),
    do: call(session_id, {:files_removed, archived_at, event?})

  @doc """
  Asks the session's harness what its agent runs with and records what has
  changed, with a `settings_in_use` event. Returns `{:ok, session}`.
  """
  def refresh_in_use(session_id), do: call(session_id, :refresh_in_use)

  @doc """
  Fills in the model and effort of closed sessions that never had them
  recorded, where the harness can still tell, which for Claude Code is for
  as long as it keeps the transcript. Joseph's ended conversations are
  left as they ended, since their logs take nothing more. Runs once when the application
  boots. A session the harness knows nothing about is left alone and
  costs one look. Returns how many sessions were filled in.
  """
  def backfill_in_use do
    closed = Session.closed_statuses()

    Repo.all(
      from s in Session,
        where:
          s.status in ^closed and s.kind != "coordinator" and not is_nil(s.harness) and
            not is_nil(s.native_session_id) and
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

  @doc """
  Cancels a session and every input still in its queue. A task's pull
  request is looked for first (`note_pull_request/1`).
  """
  def cancel(session_id, meta \\ %{}) do
    note_pull_request(session_id)
    call(session_id, {:cancel, meta})
  end

  @doc """
  Records the pull request of the branch a task works on, if `gh` knows
  one and the task has reported none (`Joseph.Workspaces.pull_request/1`).
  A task that fails or is cancelled is asked about before it ends, as one
  that completes is, because nothing is recorded for a session that has
  closed. Returns `:ok` whatever came of it.
  """
  def note_pull_request(session_id) do
    with %Session{kind: kind, pr_url: nil, workspace_id: id} = session when kind != "coordinator" <-
           get_session(session_id),
         false <- Session.closed?(session),
         url when is_binary(url) <- Joseph.Workspaces.pull_request(Joseph.Workspaces.get(id)) do
      set_pr_url(session_id, url)
    end

    :ok
  end

  @doc """
  Archives a completed, failed or cancelled session. Its agent is stopped
  and the files written for its harness go at once. What it worked in is
  kept for the grace period and then removed: see
  `Joseph.Sessions.Cleanup`.
  """
  #
  # Archiving and unarchiving hold the locks a removal of the session's
  # files takes (`Joseph.Sessions.Cleanup.holding/2`), so neither can come
  # between a removal's last check and its delete.
  def archive(session_id, meta \\ %{}) do
    archive = fn -> call(session_id, {:archive, meta}) end

    with {:ok, session} <- Joseph.Sessions.Cleanup.holding(session_id, archive) do
      Joseph.Sessions.Cleanup.after_archive(session)
      {:ok, session}
    end
  end

  @doc """
  Takes a session out of the archive, back to the status it was archived
  from: `completed`, `failed` or `cancelled`. Its log and its files area
  are there as before. Within the grace period after the archive its
  workspace is too, and nothing of it is removed later. After that what
  was removed stays removed: the workspace, unless another session still
  used it or it was a named workspace or the direct lane's checkout. The
  files written for its harness are always gone. A session that is not
  archived but closed is left as it is; any other is refused.
  """
  def unarchive(session_id, meta \\ %{}) do
    Joseph.Sessions.Cleanup.holding(session_id, fn -> call(session_id, {:unarchive, meta}) end)
  end

  ## Events

  @doc """
  Appends an event to a session's log. `attrs` takes `:type`, `:sender`,
  `:device`, `:chain_id`, `:hop` and `:payload`.
  """
  def append_event(session_id, attrs), do: call(session_id, {:append_event, attrs})

  @doc """
  Records a question from the session's agent (`request_input`) in the
  session's process, in one step with the look at the question it has
  open (`open_question/1`), so that neither an input delivered nor a
  second call can come between them. `meta` takes `:sender`.

    * `{:ok, session, event, :open}`: the same text is the open question,
      whose event this is, and nothing was written.
    * `{:ok, session, event, :asked}`: the session went to `waiting_input`
      and the question's `input_requested` event was written. Its payload
      has `replaces_open_question: true` when another question was open.

  A session that cannot go to `waiting_input`, as a closed one cannot, is
  `{:error, {:invalid_transition, from, "waiting_input"}}`. A question
  that is not a string, or a `meta` with no `:sender` string, is
  `{:error, :invalid_question}` or `{:error, :sender_required}`, and the
  session's process is not called.
  """
  def ask(session_id, question, meta)

  def ask(_session_id, question, _meta) when not is_binary(question),
    do: {:error, :invalid_question}

  def ask(session_id, question, %{sender: sender} = meta) when is_binary(sender),
    do: call(session_id, {:ask, question, meta})

  def ask(_session_id, _question, _meta), do: {:error, :sender_required}

  @doc """
  Runs `fun` in the session's process while the session is open, and
  appends the event it returns, so that the session cannot close between
  what `fun` does and its record in the log. `fun` returns `{:ok, result,
  event_attrs}`, which becomes `{:ok, result}`, or an error, returned as it
  is. A closed session runs nothing: `{:error, :closed}`.

  It holds up the session while it runs, so `fun` must be short.
  """
  def while_open(session_id, fun) when is_function(fun, 0),
    do: call(session_id, {:while_open, fun}, 15_000)

  @doc """
  Changes a task's wait for a usage limit to reset (`Joseph.Tasks.Resets`),
  in the session's own process: `{:until, at, basis}` or `{:until, at,
  basis, seen}` sets or moves the time it is tried again, `{:resume,
  seen, now}` ends the wait because the limit has reset (an idle task is
  told to carry on, a queued one is left to start) and `{:cancel, meta}`
  ends it with nothing sent, which lets a queued task start. `seen` is
  the time the caller read, nil for none: a wait that has another by now
  is left as it is, with `{:error, :wait_moved}`. `now` is the time of
  the caller's pass: when the harness is busy as at `now`
  (`Joseph.Tasks.Resets.busy?/2`), because the answer came late and
  another task was let go meanwhile, the wait stays, with `{:error,
  :busy}`. Returns
  `{:ok, session}`, or `{:error, :not_waiting}` for a session that does
  not wait, which is left as it is.
  """
  def limit_wait(session_id, change), do: call(session_id, {:limit_wait, change})

  @doc """
  Records that a worker waits for `reason`, which is not a person, until
  the time `until`, a UTC `DateTime` (`Joseph.Tasks.declare_wait/4`).
  `meta` takes `:sender`. Returns `{:ok, event}`, `{:error, :question_open}`
  while a question of the worker's own is open, `{:error, :stopped}` for a
  worker at rest that is not waiting already, or that waits for a usage
  limit, or `{:error, :closed}`.
  """
  def declare_wait(session_id, reason, %DateTime{} = until, meta),
    do: call(session_id, {:declare_wait, reason, until, meta})

  @doc """
  Has a worker that waits look again when the time it gave has come, tells
  the session upstream of one that has waited for a day in all, and leaves
  any other session as it is (`Joseph.Tasks.check_waits/1`).
  """
  def check_wait(session_id, %DateTime{} = now), do: call(session_id, {:check_wait, now})

  @doc """
  The IDs of the workers at rest that have declared a wait at some time and
  are marked as waiting, for that or for a peer, or not marked at all:
  those `check_wait/2` may have something to do for.
  """
  def with_waits do
    Repo.all(
      from s in Session,
        where: s.kind == "worker" and s.status == "idle" and is_nil(s.wait_for),
        where: is_nil(s.attention) or s.attention in ["waiting", "awaiting_peer"],
        where:
          s.id in subquery(
            from e in Event, where: e.type == "wait_declared", select: e.session_id
          ),
        select: s.id
    )
  end

  @doc "What a `wait_declared` event says: the `:reason` and `:until` when."
  def wait(%Event{type: "wait_declared", payload: payload}) do
    until = payload["until"] || payload[:until]

    until =
      with text when is_binary(text) <- until do
        {:ok, at, 0} = DateTime.from_iso8601(text)
        at
      end

    %{reason: payload["reason"] || payload[:reason], until: until}
  end

  @doc """
  What each of `sessions` that is marked as waiting (`attention: waiting`)
  waits for and until when, as a map from session ID to `wait/1`'s map,
  read in one query.
  """
  def waits(sessions) do
    ids = for %Session{attention: "waiting", id: id} <- sessions, do: id

    "wait_declared" |> latest_events(ids) |> Map.new(fn {id, event} -> {id, wait(event)} end)
  end

  @doc """
  Moves a worker that is idle waiting for a peer's reply
  (`attention: awaiting_peer`) to `attention: peer_no_reply` once it has
  nothing left to wait for, because `Joseph.Messages.check/1` has told
  Joseph that no reply came in time. Anything else is left as it is.
  """
  def peer_wait_over(session_id), do: call(session_id, :peer_wait_over)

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

  @doc """
  The events numbered `seqs` of a session, newest first: a page of a
  conversation, read without the rest of its log.
  """
  def events_at(session_id, seqs) when is_list(seqs) do
    seqs
    |> Enum.sort(:desc)
    # Within SQLite's limit on the values one query may be given.
    |> Enum.chunk_every(500)
    |> Enum.flat_map(fn chunk ->
      Repo.all(
        from e in Event,
          where: e.session_id == ^session_id and e.seq in ^chunk,
          order_by: [desc: e.seq]
      )
    end)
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
  The newest `count` events of `session_id` whose type is one of `types`,
  oldest first. The type is filtered in the query, so that other events do
  not take the room of the ones wanted.
  """
  def recent_events_of(session_id, types, count) when is_list(types) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^session_id and e.type in ^types,
        order_by: [desc: e.seq],
        limit: ^count
    )
    |> Enum.reverse()
  end

  @doc """
  What each of the tasks `session_ids` said it achieved when it completed, by its
  ID: the `outcome` of its latest `task_completed` event. A task that has
  none is left out.
  """
  def outcomes(session_ids) when is_list(session_ids) do
    for {id, %Event{payload: %{"outcome" => outcome}}} when is_binary(outcome) <-
          latest_events("task_completed", session_ids),
        into: %{},
        do: {id, outcome}
  end

  @doc """
  The latest `progress` event of each of the sessions `session_ids` that
  has one, as a map from session ID to event, read in one query.
  """
  def latest_progress(session_ids) when is_list(session_ids),
    do: latest_events("progress", session_ids)

  defp latest_events(_type, []), do: %{}

  defp latest_events(type, session_ids) do
    latest =
      from e in Event,
        where: e.type == ^type and e.session_id in ^session_ids,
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

  @doc """
  When the turn the session is in, or was last in, began: when it last
  went to `running`, except where it went back to `running` because a
  permission request was answered or expired, since a permission prompt is
  part of the turn it came in. An answer to the session's own question
  (`request_input`) begins a new turn. `nil` for a session that has never
  been in a turn.
  """
  def turn_started_at(session_id) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "status_changed" and
            fragment("json_extract(?, '$.to')", e.payload) == "running" and
            not (fragment("coalesce(json_extract(?, '$.from'), '')", e.payload) ==
                   "waiting_input" and
                   fragment("coalesce(json_extract(?, '$.reason'), '')", e.payload) in [
                     "permission_answered",
                     "permission_expired"
                   ]),
        order_by: [desc: e.seq],
        limit: 1,
        select: e.inserted_at
    )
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

  @doc "Undoes `subscribe_all/0`."
  def unsubscribe_all, do: Phoenix.PubSub.unsubscribe(@pubsub, "sessions")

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
  An idempotency key belongs to its sender: a repeat from the same sender
  with the same key queues nothing and returns the first input, and
  another sender's input with that key is not taken for it.

  The body the agent is given is the one `Joseph.Attachments.prepare/1`
  makes: the text, with anything in it that imitates a list of attachments
  taken out, and then the server's own list of the attachments, if there
  are any. The `input_queued` event keeps the text as it was written, as
  `text`, when the two differ, and the attachments. A message from the
  user may carry `:topic` (`Joseph.Topics.prepare/1`) and `:reply_to`, the
  message of Joseph's it replies to (`Joseph.Replies.prepare/1`), which
  each add a line of the server's to the body. One sent from a row of the
  "Needs you" list carries `:decision`, and is refused with
  `{:error, :decision_changed}` when the row is no longer what the user
  decided on (`Joseph.Needs.admit/3`).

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

  A session that is slow, or whose process stops in the middle of the
  call, gives no answer. The input is then looked up by its key, and is
  returned if the session had queued it. `{:error, :unanswered}` means it
  is not there, has no key to find it by, or could not be looked up,
  since what slows a session can be the database. The session may still
  take it, or have it, so send it again only with the same key.
  """
  def send_input(session_id, attrs) do
    call(
      session_id,
      {:send_input,
       attrs
       |> Joseph.Attachments.prepare()
       |> Joseph.Topics.prepare()
       |> Joseph.Replies.prepare()}
    )
  catch
    :exit, {_reason, {GenServer, :call, _}} ->
      case input_with_key(session_id, attrs[:sender], attrs[:idempotency_key]) do
        %Input{} = input -> {:ok, input}
        nil -> {:error, :unanswered}
      end
  end

  @doc """
  Runs `fun`, and returns `{:error, :unanswered}` if a session it calls
  gives no answer in time or stops in the middle of the call. Whether the
  call took effect is then not known. For callers that must carry on, such
  as a page or the scheduler.
  """
  def answered(fun) when is_function(fun, 0) do
    fun.()
  catch
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :unanswered}
  end

  defp input_with_key(_session_id, sender, key) when is_nil(sender) or is_nil(key), do: nil

  defp input_with_key(session_id, sender, key) do
    Repo.get_by(Input, session_id: session_id, sender: sender, idempotency_key: key)
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError] ->
      Logger.warning("An input could not be looked up: #{Joseph.Failure.name(error)}")
      nil
  end

  @doc """
  Which of `keys` a session has an input from `sender` with that arrived
  or is still on its way. The key of an input that was lost, because it
  was cancelled, dropped or left undelivered, counts only when the words
  were sent again (`free_key/2`) and those were not lost.
  """
  def inputs_with_keys(_sender, []), do: []

  def inputs_with_keys(sender, keys) do
    there =
      Repo.all(
        from i in Input,
          where:
            i.sender == ^sender and i.state not in @lost and
              (i.idempotency_key in ^keys or
                 fragment("substr(?, 1, instr(?, '~') - 1)", i.idempotency_key, i.idempotency_key) in ^keys),
          select: i.idempotency_key
      )
      |> MapSet.new(&(&1 |> String.split("~") |> hd()))

    Enum.filter(keys, &(&1 in there))
  end

  @doc """
  The key to send an input from `sender` with that has the key `key`: the
  key itself, or for each input that was lost with it one with a number
  after it. A lost input keeps its key, so the same words sent again
  under it would be taken for sent already.
  """
  def free_key(sender, key) do
    lost =
      Repo.aggregate(
        from(i in Input,
          where:
            i.sender == ^sender and i.state in @lost and
              (i.idempotency_key == ^key or
                 fragment("substr(?, 1, ?)", i.idempotency_key, ^(String.length(key) + 1)) ==
                   ^(key <> "~"))
        ),
        :count
      )

    if lost == 0, do: key, else: "#{key}~#{lost}"
  end

  @doc """
  Cancels an input that is not known to have been delivered. It comes back
  `cancelled` when the agent never had it, and `dropped` when it was typed
  in and nobody knows whether it arrived. Nothing is taken out of the
  agent's terminal.
  """
  def cancel_input(session_id, input_seq, meta \\ %{}) do
    call(session_id, {:cancel_input, input_seq, meta})
  end

  @doc """
  The input that holds up the session, because it was typed into the
  terminal and nobody knows whether it arrived: `{input, hold}`, or `nil`.
  `hold` is the number that `resolve_input/4` takes.
  """
  def unconfirmed_input(session_id) do
    with %Input{} = input <-
           Repo.one(
             from i in Input,
               where: i.session_id == ^session_id and i.state == "unconfirmed",
               order_by: i.seq,
               limit: 1
           ),
         %Event{type: "input_unconfirmed", seq: hold} <- last_doubt(session_id, input.seq) do
      {input, hold}
    else
      _ -> nil
    end
  end

  @doc """
  Settles the input that `unconfirmed_input/1` gives: `"send_again"` queues
  it once more, and the agent then gets it twice if it had arrived, and
  `"drop"` leaves it. `{:error, :settled}` when `hold` is no longer what
  holds up the session, because somebody chose already or the agent turned
  out to have the input.
  """
  def resolve_input(session_id, hold, action, meta \\ %{})
      when action in ["send_again", "drop"] do
    call(session_id, {:resolve_input, hold, action, meta})
  end

  @doc """
  What waits in a session whose attention is `message_waiting`: a map with
  `:reason`, as the adapter or the server last gave it (`"draft"`, for
  example), and `:input`, the message that `drop_waiting/3` can drop. That
  is `nil` when it is the agent's start that waits. `nil` for any other
  session.
  """
  def waiting_message(%Session{attention: "message_waiting", id: id} = session) do
    last =
      Repo.one(
        from e in Event,
          where: e.session_id == ^id and e.type in ["input_held", "input_waiting"],
          order_by: [desc: e.seq],
          limit: 1
      )

    seq = if last && session.status != "starting", do: last.payload["input_seq"]

    %{
      reason: last && last.payload["reason"],
      input: seq && Repo.get_by(Input, session_id: id, seq: seq, state: "queued")
    }
  end

  def waiting_message(%Session{}), do: nil

  @doc """
  Drops a message that waits to be typed in, as the user chose on the page.
  The session's own process does the typing, so by the time it answers here
  the message has either gone to the agent or never will.
  `{:error, :settled}` when it has gone, or was settled some other way.
  Nothing is taken out of the agent's terminal.
  """
  def drop_waiting(session_id, input_seq, meta \\ %{}) do
    call(session_id, {:drop_waiting, input_seq, meta})
  end

  @doc """
  An input as it stands with the agent. One that is queued again after it
  was typed in is not known to be new to the agent, so its state here is
  `unconfirmed`.
  """
  def known(%Input{state: "queued"} = input) do
    if last_doubt(input.session_id, input.seq),
      do: %{input | state: "unconfirmed"},
      else: input
  end

  def known(%Input{} = input), do: input

  @doc """
  The last event that left open whether the agent has an input
  (`input_unconfirmed`) or that put it back in the queue after it was
  typed in (`input_requeued`), or `nil`. Every delivery asks for it, so it
  reads the partial index `events_input_doubt_index`. The types are written
  out in SQL because SQLite uses that index only for the same words, and
  Ecto makes a subquery of `in`.
  """
  def last_doubt(session_id, input_seq) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id,
        where: fragment("? IN ('input_unconfirmed', 'input_requeued')", e.type),
        where: fragment("json_extract(?, '$.input_seq')", e.payload) == ^input_seq,
        order_by: [desc: e.seq],
        limit: 1
    )
  end

  @doc "Lists a session's inputs in arrival order, optionally only those in `:state`."
  def list_inputs(session_id, opts \\ []) do
    query = from i in Input, where: i.session_id == ^session_id, order_by: i.seq
    query = if state = opts[:state], do: where(query, [i], i.state == ^state), else: query
    Repo.all(query)
  end

  @doc """
  The inputs of a session numbered `seqs`, in arrival order. The numbers go
  to the database as one value, so there can be any number of them.
  """
  def inputs_at(session_id, seqs) do
    Repo.all(
      from i in Input,
        where: i.session_id == ^session_id,
        where: fragment("? IN (SELECT value FROM json_each(?))", i.seq, ^Jason.encode!(seqs)),
        order_by: i.seq
    )
  end

  @doc """
  The newest `limit` of a session's inputs, in arrival order, without
  their bodies: maps of `:seq`, `:state`, `:sender` and
  `:idempotency_key`, for a status read that has no use for the text and
  should not load a long task's whole history. Also gives how many
  inputs the session has in all: `{inputs, total}`.
  """
  def recent_input_heads(session_id, limit) when is_integer(limit) and limit >= 0 do
    heads =
      Repo.all(
        from i in Input,
          where: i.session_id == ^session_id,
          order_by: [desc: i.seq],
          limit: ^limit,
          select: %{
            seq: i.seq,
            state: i.state,
            sender: i.sender,
            idempotency_key: i.idempotency_key
          }
      )

    total = Repo.one(from i in Input, where: i.session_id == ^session_id, select: count(i.seq))
    {Enum.reverse(heads), total}
  end

  ## Processes

  @doc """
  Starts the session's process unless it is already running. The process
  is started through the session's crash budget
  (`Joseph.Sessions.CrashBudget`), which refuses a session whose process
  has just crashed too often: that is `{:error, :crash_loop}`.
  """
  def ensure_started(session_id) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(@supervisor, CrashBudget.session_spec(session_id)) do
          {:ok, pid} -> {:ok, pid}
          :ignore -> {:error, :crash_loop}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, {:shutdown, :not_found}} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Starts a process for every session that is not completed, failed,
  cancelled or archived. `Joseph.Sessions.Resumer` runs it when the
  application boots and whenever the session supervisor has been started
  again. Returns how many were started, or were running already, and the
  sessions that could not be started, with the reason.
  """
  def resume_active do
    closed = Session.closed_statuses()

    Repo.all(from s in Session, where: s.status not in ^closed, select: s.id)
    |> Enum.reduce({0, []}, fn session_id, {started, failed} ->
      case ensure_started(session_id) do
        {:ok, _pid} -> {started + 1, failed}
        {:error, reason} -> {started, [{session_id, reason} | failed]}
      end
    end)
    |> then(fn {started, failed} -> {started, Enum.reverse(failed)} end)
  end

  # Tests shorten it.
  defp call_timeout, do: Application.get_env(:joseph, __MODULE__, [])[:call_timeout] || 5_000

  # A process that has just died can still be in the registry for a moment.
  # `:noproc` means the message was never delivered, so trying again is safe.
  # So does a `:normal` stop while the message waited in the mailbox: the
  # process only stops so after answering the call it handled, as an
  # archived session's does, so a call that saw it stop unanswered was
  # never handled. It is sent again to a new process, which reads the
  # session as it is now. Any other exit, a crash or a time-out, is not
  # caught, since the call may have been handled.
  defp call(session_id, message, timeout \\ call_timeout(), attempts \\ 5) do
    with {:ok, _pid} <- ensure_started(session_id) do
      try do
        GenServer.call(Server.via(session_id), message, timeout)
      catch
        :exit, {reason, {GenServer, :call, _}} = exit ->
          cond do
            not stopped_unanswered?(reason) ->
              :erlang.raise(:exit, exit, __STACKTRACE__)

            attempts > 1 ->
              Process.sleep(10)
              call(session_id, message, timeout, attempts - 1)

            true ->
              {:error, :unavailable}
          end
      end
    end
  end

  defp stopped_unanswered?(:noproc), do: true
  defp stopped_unanswered?(:normal), do: true
  defp stopped_unanswered?(_reason), do: false

  defp topic(session_id), do: "session:" <> session_id
end
