defmodule Joseph.Tasks do
  @moduledoc """
  The task operations behind the MCP tools of the same names.

  A task is a worker or long-running session. Joseph's own session is
  never a task, so these functions cannot be pointed at it.

  Every function takes the calling session first. The caller is recorded as
  the sender of whatever the call writes.

  A request for a task goes through the delegation policy
  (`Joseph.Policy`), which decides whether it becomes a new session, waits,
  or joins a session that is already working in the same workspace.
  """

  alias Joseph.Artefacts
  alias Joseph.Attachments
  alias Joseph.Harness
  alias Joseph.Messages
  alias Joseph.Policy
  alias Joseph.Preferences
  alias Joseph.Projects
  alias Joseph.Secrets
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks.Dispatcher
  alias Joseph.Tasks.Endings
  alias Joseph.Tasks.Handover
  alias Joseph.Tasks.Resets
  alias Joseph.Widgets.Requests

  require Logger
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @task_kinds ~w(worker long-running)
  @closed Session.closed_statuses()

  @recent_events 20

  ## Used by Joseph and `ops`

  @doc """
  Asks for a task, and lets the delegation policy decide what that does.

  `attrs` takes `:brief`, and optionally `:name`, `:harness`, `:model`,
  `:effort`, `:priority`, `:attachments` and `:workspace`: `%{type: "scratch"}`,
  `%{type: "none"}`, `%{type: "named", name: name}` or
  `%{type: "repo", repo: name}` with an optional `:branch` and `:lane` (see
  `Joseph.Workspaces.create/2`). With `after_reset: true` a new task whose
  harness has used up its allowance waits in the queue and starts once the
  limit has reset (`Joseph.Tasks.Resets`). Harness and workspace default to what the
  policy says. So do model and effort: for the policy's default harness
  the policy's defaults, and for another harness what the user chose for
  it in the web app (`Joseph.Preferences`); `"default"` for either leaves
  it to the harness. A model or
  effort the harness does not take is an error, and nothing is created.

  `:attachments` is a list of the ids of files the user attached to a
  message to the caller. The task is given the brief with a list of those
  files and their paths after it (`Joseph.Attachments`). An id that did
  not come with a message to the caller is an error, and nothing is
  created.

  Returns `{:ok, %{task: session, decision: decision, rule: rule}}`, where
  `rule` is the setting that decided and `decision` is one of:

    * `"started"`: a new session, whose agent has the brief
    * `"queued"`: a new session that waits for its workspace or for
      `delegation.max_concurrent`, and starts by itself
    * `"joined"`: the brief went to `task`, the session already working in
      that workspace, as an input. The result has it as `:input`, whose
      `state` says how far it has got (see `send_to_task/4`)
    * `"ask"`: nothing was done, because `task` is busy in that workspace
      and the policy says to ask the user, or because the request would
      have joined `task` but names a harness, model or effort that `task`
      is not running with. A session keeps what it was launched with.

  The decision is written to the log of the session it concerns as a
  `policy_decision` event (for `"ask"`, the caller's log).
  """
  def delegate(%Session{} = caller, %{brief: brief} = attrs) when is_binary(brief) do
    delegate(caller, attrs, 3)
  end

  # A workspace that is there when it is looked up can be removed by the
  # clean-up, or relabelled by another request, before the task is created
  # in it (`create_in/2`). The next try looks again.
  defp delegate(caller, attrs, tries) do
    case caller |> delegate_once(attrs) |> sandbox_ignored() do
      {:error, reason} when reason in [:workspace_removed, :workspace_changed] and tries > 1 ->
        delegate(caller, attrs, tries - 1)

      result ->
        result
    end
  end

  defp delegate_once(caller, %{brief: brief} = attrs) do
    with {:ok, attachments} <- Attachments.fetch_for(caller, attrs[:attachments]),
         {:ok, policy} <- Preferences.policy(),
         settings = settings(attrs, policy),
         :ok <- Harness.check(settings.harness, settings.model, settings.effort),
         :ok <- check_progress(attrs[:progress]),
         spec = attrs[:workspace] || %{type: policy.default_workspace},
         peers = List.wrap(attrs[:peers]),
         :ok <-
           check_peers(caller, peers, peer_target(spec, policy, attrs), attrs[:peer_purpose]),
         {:ok, sandbox} <- sandbox(spec, settings.harness),
         {:ok, workspace} <-
           Workspaces.create(spec,
             name: attrs[:name],
             scratch_ttl: policy.scratch_ttl,
             git_mode: policy.git_mode,
             sandbox: sandbox != nil
           ) do
      occupant = Workspaces.active_session(workspace)

      case decide(policy, occupant, asked(attrs)) do
        {:join, rule} ->
          # The peers are checked again against the task the start joins,
          # whose own links count.
          with :ok <- check_peers(caller, peers, occupant, attrs[:peer_purpose]),
               {lines, refused} = link_peers(caller, occupant, peers, attrs[:peer_purpose]),
               {:ok, input} <-
                 send_brief(occupant.id, %{
                   body: brief <> lines,
                   sender: sender(caller),
                   attachments: attachments
                 }),
               {:ok, result} <- decided(caller, occupant, policy, "joined", rule) do
            {:ok,
             result
             |> Map.put(:input, input)
             |> refused_peers(refused)
             |> after_reset_ignored(attrs)}
          end

        {:ask, rule} ->
          record_decision(caller, caller, policy, "ask", rule, %{task_id: occupant.id})
          {:ok, %{task: occupant, decision: "ask", rule: rule}}

        {_new_or_behind, rule} ->
          session_attrs = %{
            kind: "worker",
            name: attrs[:name],
            harness: settings.harness,
            model: settings.model,
            effort: settings.effort,
            parent_id: caller.id,
            origin: attrs[:origin] || sender(caller),
            priority: attrs[:priority] || 0,
            config_version: policy.version,
            progress: attrs[:progress]
          }

          session_attrs =
            if sandbox,
              do: Map.merge(session_attrs, %{sandbox: true, sandbox_rule: sandbox}),
              else: session_attrs

          session_attrs =
            with true <- attrs[:after_reset] == true,
                 {:ok, at} <- Resets.start_after(settings.harness, settings.model) do
              Map.merge(session_attrs, %{wait_for: settings.harness, wait_until: at})
            else
              _ -> session_attrs
            end

          with {:ok, task} <- create_in(workspace, session_attrs),
               {lines, refused} = link_peers(caller, task, peers, attrs[:peer_purpose]),
               {:ok, _input} <-
                 send_brief(task.id, %{
                   body: brief <> not_fetched_line(workspace) <> lines,
                   sender: sender(caller),
                   attachments: attachments
                 }) do
            :ok = Dispatcher.dispatch()

            with {:ok, result} <-
                   started_or_queued(caller, Sessions.get_session(task.id), policy, rule),
                 do: {:ok, result |> refused_peers(refused) |> not_fetched(workspace)}
          end
      end
    end
  end

  # Whether the new task is to run in the sandbox, settled before its
  # workspace is made: the setting that decided, or `nil` for a task
  # outside it. A sandboxed task on a repository gets a repository of its
  # own, so the workspace has to be made for the answer, and a task that
  # must be sandboxed and cannot be, with this harness or on this
  # server, is refused before anything is made or changed for it.
  defp sandbox(spec, harness) when is_map(spec) do
    type = spec[:type] || "none"

    with {:ok, :on, rule} <- Joseph.Sandbox.wanted(type, if(type == "repo", do: spec[:repo])),
         {:ok, adapter} <- Harness.fetch(harness),
         :ok <- Joseph.Sandbox.able(adapter, harness, type, spec[:lane]) do
      {:ok, rule}
    else
      {:ok, :off, _rule} -> {:ok, nil}
      :error -> {:error, {:sandbox, {:harness, harness}}}
      {:error, reason} -> {:error, {:sandbox, reason}}
    end
  end

  # What is no workspace at all is refused where workspaces are made.
  defp sandbox(_spec, _harness), do: {:ok, nil}

  # A brief has a key, so that one a slow session gave no answer to can be
  # sent again and is still queued once.
  defp send_brief(session_id, attrs, tries \\ 3) do
    attrs = Map.put_new_lazy(attrs, :idempotency_key, fn -> "brief:" <> Ecto.UUID.generate() end)

    case Sessions.send_input(session_id, attrs) do
      {:error, :unanswered} when tries > 1 -> send_brief(session_id, attrs, tries - 1)
      result -> result
    end
  end

  # What the peers are checked against before anything is made: the task
  # in the named workspace the start would go to, whose own links count
  # and which a peer may be linked to already, when the policy would have
  # the start join it, or else the new task. A start that does join checks
  # again against the task it joins, which is the one that counts if the
  # policy's answer has changed in between.
  defp peer_target(spec, policy, attrs) do
    with %Workspace{} = workspace <- Workspaces.existing(spec),
         %Session{} = occupant <- Workspaces.active_session(workspace),
         {:join, _rule} <- decide(policy, occupant, asked(attrs)) do
      occupant
    else
      _none -> spec
    end
  end

  # A section of the policy that was left out for a mistake in it
  # (`Joseph.Policy.load/0`) is no secret: Joseph is told with the task.
  defp sandbox_ignored({:ok, %{decision: decision} = result}) when decision != "ask" do
    case Policy.load() do
      {:ok, %Policy{sandbox_problem: problem}} when is_binary(problem) ->
        {:ok, Map.put(result, :sandbox_ignored, Joseph.Sandbox.ignored(problem))}

      _ ->
        {:ok, result}
    end
  end

  defp sandbox_ignored(result), do: result

  # A refusal of the peers `start_task` named says so, so that Joseph is
  # told which peer and which rule, and that no task was started.
  defp check_peers(caller, peers, target, purpose) do
    case Messages.check_peers(caller, peers, target, purpose) do
      :ok -> :ok
      {:error, reason} -> {:error, {:peers, reason}}
    end
  end

  # Links a task to the peers `start_task` named, which were checked
  # before the task was made, and gives the lines its brief ends with,
  # with the peers that were refused all the same (by a link made in
  # between). Each refusal is written in Joseph's log, and the result of
  # `start_task` lists them.
  defp link_peers(_caller, _task, [], _purpose), do: {"", []}

  defp link_peers(caller, task, peers, purpose) do
    {links, refused} =
      Enum.reduce(Enum.uniq(peers), {[], []}, fn peer, {links, refused} ->
        case Messages.link(caller, task.id, peer, purpose, brief: task.id) do
          {:ok, link} ->
            {[link | links], refused}

          {:error, reason} ->
            why = Joseph.MCP.MessageTools.message(reason)

            Sessions.append_event(caller.id, %{
              type: "peer_link_refused",
              sender: "server",
              payload: %{task_id: task.id, peer: to_string(peer), reason: why}
            })

            {links, [%{peer: to_string(peer), reason: why} | refused]}
        end
      end)

    {Messages.brief_lines(task, Enum.reverse(links)), Enum.reverse(refused)}
  end

  # A new worktree whose branch was cut from what was last fetched, because
  # the server would not fetch or could not, says so to the task and to
  # Joseph.
  defp not_fetched_line(%Workspace{fetch_refused: reason}) when is_binary(reason),
    do: not_fetched_line("did not fetch", reason)

  defp not_fetched_line(%Workspace{fetch_failed: reason}) when is_binary(reason),
    do: not_fetched_line("tried to fetch and could not", reason)

  defp not_fetched_line(_workspace), do: ""

  defp not_fetched_line(what, reason),
    do:
      "\n\nBefore making this worktree the server #{what} from the repository's remote, " <>
        "because #{reason}. The branch starts from what was last fetched, " <>
        "which may be out of date."

  defp not_fetched(result, %Workspace{fetch_refused: reason}) when is_binary(reason),
    do: Map.put(result, :fetch_refused, reason)

  defp not_fetched(result, %Workspace{fetch_failed: reason}) when is_binary(reason),
    do: Map.put(result, :fetch_failed, reason)

  defp not_fetched(result, _workspace), do: result

  # Only a new task can wait for a reset before it starts. A brief that
  # joined an open task has gone to it, and the caller is told.
  defp after_reset_ignored(result, %{after_reset: true}) do
    Map.put(
      result,
      :after_reset_ignored,
      "The brief joined a task that is already open and was sent to it at once: " <>
        "only a new task can wait for the reset before it starts."
    )
  end

  defp after_reset_ignored(result, _attrs), do: result

  defp refused_peers(result, []), do: result
  defp refused_peers(result, refused), do: Map.put(result, :peers_refused, refused)

  defp check_progress(nil), do: :ok

  defp check_progress(level) do
    if level in Session.progress_levels(), do: :ok, else: {:error, {:invalid_progress, level}}
  end

  # What a new session is launched with: what the request names, and for
  # the rest the policy's defaults, where what the user chose in the web
  # app comes before AGENTS.md. The policy's default model and effort
  # belong to its default harness, so they are not carried over to another;
  # a task in another harness gets what the user chose for that harness in
  # the web app, if anything. A request that says `default` gets the
  # harness's own choice.
  defp settings(attrs, policy) do
    harness = attrs[:harness] || policy.default_harness

    defaults =
      if harness == policy.default_harness,
        do: %{model: policy.default_model, effort: policy.default_effort},
        else: Map.get(policy.harness_defaults, harness, %{})

    %{
      harness: harness,
      model: choose(attrs, :model, defaults[:model]),
      effort: choose(attrs, :effort, defaults[:effort])
    }
  end

  defp choose(attrs, key, default) do
    if is_binary(attrs[key]), do: Harness.setting(attrs[key]), else: default || nil
  end

  # The settings the request names outright, which are the ones a session
  # it joins has to match.
  defp asked(attrs) do
    for key <- [:harness, :model, :effort], is_binary(attrs[key]), into: %{} do
      {key, if(key == :harness, do: attrs[key], else: Harness.setting(attrs[key]))}
    end
  end

  # A running session keeps the harness, model and effort it was launched
  # with. A request that names others cannot join it without dropping what
  # was asked for, so it is turned back for the user to decide.
  defp decide(policy, occupant, asked) do
    case Policy.decide(policy, occupant) do
      {:join, rule} ->
        case for key <- [:harness, :model, :effort],
                 is_map_key(asked, key) and Map.get(occupant, key) != asked[key],
                 do: key do
          [] -> {:join, rule}
          differing -> {:ask, "the session there has another #{Enum.join(differing, " and ")}"}
        end

      decision ->
        decision
    end
  end

  defp started_or_queued(caller, %Session{status: "queued"} = task, policy, rule) do
    rule =
      case Dispatcher.waiting_for(task, policy) do
        :max_concurrent -> "delegation.max_concurrent=#{policy.max_concurrent}"
        {:reset, harness} -> "after_reset: waits for the limit of #{harness} to reset"
        _workspace_or_nil -> rule
      end

    decided(caller, task, policy, "queued", rule)
  end

  defp started_or_queued(caller, task, policy, rule),
    do: decided(caller, task, policy, "started", rule)

  defp decided(caller, task, policy, decision, rule) do
    record_decision(caller, task, policy, decision, rule, %{})
    {:ok, %{task: Sessions.get_session(task.id), decision: decision, rule: rule}}
  end

  defp record_decision(caller, session, policy, decision, rule, extra) do
    Sessions.append_event(session.id, %{
      type: "policy_decision",
      sender: sender(caller),
      payload: Map.merge(extra, %{decision: decision, rule: rule, config_version: policy.version})
    })
  end

  @doc """
  `delegate/2`, returning only the session: `{:ok, task}`. A request the
  policy answers with `"ask"` returns `{:error, {:ask_user, task_id}}`.
  """
  def start_task(%Session{} = caller, attrs) do
    case delegate(caller, attrs) do
      {:ok, %{decision: "ask", task: task}} -> {:error, {:ask_user, task.id}}
      {:ok, %{task: task}} -> {:ok, task}
      {:error, reason} -> {:error, reason}
    end
  end

  # A workspace made for a session that was then not created is removed.
  # The session is created under the workspace's lock, so the clean-up
  # cannot remove a kept worktree between finding it and the new task
  # holding it, and with the branch it asked for, which the worktree's row
  # may not name by the time the task starts.
  defp create_in(%Workspace{} = workspace, session_attrs) do
    result =
      Workspaces.occupy(workspace, fn workspace ->
        session_attrs
        |> Map.merge(%{workspace_id: workspace.id, branch: Workspaces.task_branch(workspace)})
        |> Sessions.create_session()
      end)

    case result do
      # The workspace was not taken, so it is not this request's to release.
      {:error, reason} when reason in [:workspace_removed, :workspace_changed] ->
        result

      {:error, {:worktree_held, _path, _branch}} ->
        result

      {:error, reason} ->
        Workspaces.release(workspace)
        {:error, reason}

      ok ->
        ok
    end
  end

  @doc """
  Lists tasks, oldest first. Options: `:status` and `:include_archived`,
  and the others `Joseph.Sessions.list_sessions/1` takes, among them
  `order: :newest`, `:limit` and `:offset` for one page of the list.
  """
  def list_tasks(opts \\ []) do
    opts |> Keyword.put(:kinds, @task_kinds) |> Sessions.list_sessions()
  end

  @doc "How many tasks each group of the list holds, for the options `count_tasks/1` takes."
  def group_counts(opts \\ []) do
    opts |> Keyword.put(:kinds, @task_kinds) |> Sessions.group_counts()
  end

  @doc "How many tasks `list_tasks/1` would list with the same options."
  def count_tasks(opts \\ []) do
    opts |> Keyword.put(:kinds, @task_kinds) |> Sessions.count_sessions()
  end

  @doc """
  Where the tasks that are not archived stand, all together, for the dot on
  the button that opens the tasks panel. Returns a map of counts and the
  state the counts come to:

    * `:needs_you`, tasks waiting for input or with an `attention`
    * `:queued`, tasks queued or starting
    * `:running`, tasks in a turn
    * `:total`, every task that is not archived
    * `:state`, the first that applies of `:pending` (a task needs the
      user, or is queued or starting), `:running`, `:done` (there are
      tasks and none of the above) and `:none` (no tasks)

  A task that failed or was cancelled counts as done: it has told Joseph
  already, and its card says how it ended.
  """
  def summary do
    counts = Sessions.count_by_status(kinds: @task_kinds)

    count = fn keep? ->
      for {status, attention?, n} <- counts,
          keep?.(status, attention?),
          reduce: 0,
          do: (acc -> acc + n)
    end

    summary = %{
      needs_you: count.(fn status, attention? -> attention? or status == "waiting_input" end),
      queued:
        count.(fn status, attention? -> not attention? and status in ~w(queued starting) end),
      running: count.(fn status, attention? -> not attention? and status == "running" end),
      total: count.(fn _status, _attention? -> true end)
    }

    Map.put(summary, :state, summary_state(summary))
  end

  defp summary_state(%{needs_you: n, queued: q}) when n + q > 0, do: :pending
  defp summary_state(%{running: r}) when r > 0, do: :running
  defp summary_state(%{total: t}) when t > 0, do: :done
  defp summary_state(_summary), do: :none

  @doc """
  Fetches a task with its most recent events. With `:caller`, the caller
  must be one that may read the task (`read_log/3`'s rule): Joseph's
  session in use, or a session it descends from. `{:error, {:not_yours,
  :task}}` otherwise.
  """
  def get_task(id, opts \\ []) do
    with {:ok, task} <- fetch_task(id),
         :ok <- may_get(opts[:caller], task) do
      events = Sessions.recent_events(task.id, opts[:events] || @recent_events)
      {:ok, task, events}
    end
  end

  # Statuses in which a session's agent still has a terminal.
  @live ~w(starting running waiting_input idle)

  # The screen is 200 columns by 50 lines at the most.
  @screen_chars 6_000

  @doc """
  Reads what the task `id` did and said, from the log its harness keeps,
  and what its terminal shows now.

  `opts` takes `:limit`, `:before`, `:after` (see `Joseph.Transcript.new/1`),
  `:max_chars`, the most characters of any one entry, and `:screen`,
  whether the terminal is wanted. The screen is given unless `:before`
  asks for an earlier page, or `:screen` is `false`.

  A session may read the logs of the tasks it started and of theirs.
  Joseph's session in use may read the log of every task, since tasks
  left by an earlier conversation report to it too. Nobody can read
  Joseph's own session this way: it is not a task. The log is found from the task
  alone, so there is no path to give.

  Returns `{:ok, {:log, log}}`, where `log` has:

    * `:task`, the session
    * `:entries`, oldest first, each as `Joseph.Transcript` describes
      with its number as `:n`, shortened and with obvious secrets taken
      out (`Joseph.Transcript.present/2`)
    * `:total`, how many entries the log has, and `:earlier`, whether
      there are entries before the first one given that were asked for
      and did not fit
    * `:skipped`, how many entries could not be read
    * `:log_unavailable`, why there are no entries, when the log could
      not be read at all
    * `:screen`, a map with `:text` and `:state`, or `nil`, and
      `:screen_unavailable`, why it is `nil` when it was wanted

  A log that cannot be read is not an error, because the screen may be
  all there is to see. `{:error, :not_yours}` is for a task the caller may
  not read.
  """
  def read_log(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id),
         :ok <- may_read(caller, task) do
      log =
        case Harness.transcript(task, Enum.to_list(Map.take(opts, [:limit, :before, :after]))) do
          {:ok, read} ->
            %{
              entries: Joseph.Transcript.present(read.entries, opts[:max_chars]),
              total: read.total,
              earlier: read.earlier,
              skipped: read.skipped,
              log_unavailable: nil
            }

          {:error, reason} ->
            %{
              entries: [],
              total: 0,
              earlier: false,
              skipped: 0,
              log_unavailable: no_log(task, reason)
            }
        end

      wanted? = if is_boolean(opts[:screen]), do: opts[:screen], else: opts[:before] == nil
      {:ok, {:log, log |> Map.put(:task, task) |> Map.merge(screen(task, wanted?))}}
    end
  end

  defp may_get(nil, _task), do: :ok

  defp may_get(caller, task) do
    with {:error, :not_yours} <- may_read(caller, task), do: {:error, {:not_yours, :task}}
  end

  defp may_read(%Session{id: caller_id}, %Session{} = task) do
    coordinator? = match?(%Session{id: ^caller_id}, Sessions.coordinator())
    if coordinator? or caller_id in ancestors(task), do: :ok, else: {:error, :not_yours}
  end

  # The sessions `session` descends from, nearest first. The depth is
  # bounded in case the rows ever hold a loop.
  defp ancestors(session, depth \\ 32)
  defp ancestors(%Session{parent_id: nil}, _depth), do: []
  defp ancestors(_session, 0), do: []

  defp ancestors(%Session{parent_id: parent_id}, depth) do
    case Sessions.get_session(parent_id) do
      %Session{} = parent -> [parent.id | ancestors(parent, depth - 1)]
      nil -> [parent_id]
    end
  end

  defp no_log(task, :not_supported),
    do: "the #{task.harness || "task's"} harness keeps no log that can be read"

  defp no_log(_task, :not_started), do: "the task has not been launched, so it has no log yet"

  defp no_log(_task, :missing),
    do:
      "the harness has no log for this task. It may have been removed since the task " <>
        "ran, or the task may not have written anything yet"

  defp no_log(_task, reason), do: "the log could not be read: #{inspect(reason)}"

  defp screen(_task, false), do: %{screen: nil, screen_unavailable: nil}

  defp screen(%Session{status: status} = task, true) when status in @live do
    case Harness.screen(task) do
      {:ok, %{text: text} = screen} ->
        {text, _full} =
          text |> Secrets.masked(rows: true) |> Joseph.Transcript.shorten(@screen_chars)

        %{screen: %{text: text, state: screen[:state]}, screen_unavailable: nil}

      {:error, :not_supported} ->
        %{
          screen: nil,
          screen_unavailable: "the #{task.harness || "task's"} harness has no terminal to read"
        }

      {:error, _reason} ->
        %{screen: nil, screen_unavailable: "the task's terminal is not there"}
    end
  end

  defp screen(%Session{status: status}, true),
    do: %{screen: nil, screen_unavailable: "the task is #{status}, so it has no terminal"}

  @doc """
  Sends `body` to a task as input. Returns the input, whose `state` says
  how far it has got: `delivered` to an agent that was waiting, `sent` to
  one in the middle of a turn, or `queued` until the agent can take it.
  `unconfirmed` means that the terminal gave no answer when it was typed,
  so nobody knows whether the agent has it. The user settles that on the
  task's page.

  Whatever the state, the input is not dropped: the task cannot complete
  without its agent being shown it, and if the task fails or is cancelled
  first, the session upstream of it gets an `input_undelivered` report.
  A repeat with the same `:idempotency_key` sends nothing and returns the
  input as it is now.

  A task that waits for an answer takes only the answer, with the number
  of its question in `opts[:question]` (`Joseph.Needs.admit/3`).

  `opts[:attachments]` is a list of the ids of files the user attached to
  a message to the caller, which go to the task as they do with
  `delegate/2`. An id that did not is an error, and nothing is sent.
  """
  def send_to_task(%Session{} = caller, id, body, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id),
         {:ok, attachments} <- Attachments.fetch_for(caller, opts[:attachments]) do
      Sessions.send_input(task.id, %{
        body: body,
        sender: sender(caller),
        idempotency_key: opts[:idempotency_key],
        attachments: attachments,
        question: opts[:question]
      })
    end
  end

  def cancel_task(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.cancel(task.id, meta(caller, opts))
    end
  end

  @doc """
  Ends the wait of the task `id` for a usage limit to reset
  (`Joseph.Tasks.Resets`) and keeps the task: an idle one stays idle and
  is not told to carry on, and a queued one starts when it otherwise can.
  Returns `{:ok, session}`, or `{:error, :not_waiting}`.
  """
  def cancel_wait(%Session{} = caller, id) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.limit_wait(task.id, {:cancel, %{sender: sender(caller)}})
    end
  end

  def archive_task(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.archive(task.id, meta(caller, opts))
    end
  end

  @doc """
  Takes the task `id` out of the archive for `caller`, with
  `Joseph.Sessions.unarchive/2`. Within the grace period after the archive
  its workspace is still there and stays; after it, the task comes back
  without it. Returns `{:ok, session}` or `{:error, reason}`.

  No MCP tool calls it yet: the dashboard unarchives through
  `Joseph.Sessions` directly, and whether Joseph gets an `unarchive_task`
  tool is still to be decided.
  """
  def unarchive_task(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.unarchive(task.id, meta(caller, opts))
    end
  end

  ## Used by Joseph alone

  @doc """
  Records `message` for the user as a `user_notified` event in
  Joseph's log. Only Joseph contacts the user.

  `about` says which projects the message is about, as a list of task IDs,
  task names and project names (see `Joseph.Projects.about/1`). An empty
  list means none. Left out, the projects are worked out from the turn
  (`Joseph.Projects.inferred/1`). The event holds them as `projects`, and
  the web app colours the message by them. It holds the IDs of the tasks
  the message is about as `tasks`, given or worked out in the same way
  (`Joseph.Projects.tags/2`), and the dashboard filters by them.
  `tasks_source` says which: `about` for tasks that were named, `turn` for
  those worked out. Only a named task ties a question to that task in the
  "Needs you" list (`Joseph.Needs`).

  `reactions` is a list of emoji the user may answer with at a tap (see
  `Joseph.Reactions.options/1`). The event holds them as `reactions`, and
  a list that is not valid is refused with `{:error, message}` and
  nothing is recorded.

  `topics` names the topics the message is filed under, one to
  `Joseph.Topics.max_per_message/0` of them. Left out, they are worked out
  (`Joseph.Topics.for_notify/3`), so every message has at least one. The
  event holds them as `topics`, with `topics_source` saying where they
  came from, and the user messages the message answers as `answers`,
  which are filed under the same topics. A name that is not
  allowed is refused with `{:error, message}` and nothing is recorded.

  `opts` may hold `:title`, a few words that name a question in the
  "Needs you" list (`Joseph.Needs.title/1`), and `:replaces`, the number
  of an earlier message of this conversation whose question this message
  replaces or withdraws. The event holds them as `title` and `replaces`.
  With reactions it may also hold `:later` or `:default`, which put the
  question in Later (`Joseph.Needs.later/4`), as `later` in the event.
  """
  def notify_user(
        %Session{kind: "coordinator"} = caller,
        message,
        about \\ nil,
        reactions \\ nil,
        topics \\ nil,
        opts \\ %{}
      )
      when is_binary(message) do
    with {:ok, options} <- Joseph.Reactions.options(reactions),
         {:ok, title} <- Joseph.Needs.title(opts[:title]),
         {:ok, replaces} <- replaced(caller, opts[:replaces]),
         {:ok, later} <- later(caller, options, opts[:later], opts[:default]),
         %{projects: projects, tasks: tasks} = Projects.tags(caller, about),
         :ok <-
           if(options == [] or later,
             do: :ok,
             else: Joseph.Needs.room(caller, if(about, do: tasks, else: []), replaces)
           ),
         {:ok, topics, answers, source} <- Joseph.Topics.for_notify(caller, topics, tasks) do
      payload = %{
        message: message,
        projects: projects,
        tasks: tasks,
        tasks_source: if(is_nil(about), do: "turn", else: "about"),
        topics: topics,
        topics_source: source,
        answers: answers
      }

      payload = if options == [], do: payload, else: Map.put(payload, :reactions, options)
      payload = if title, do: Map.put(payload, :title, title), else: payload
      payload = if replaces, do: Map.put(payload, :replaces, replaces), else: payload
      payload = if later, do: Map.put(payload, :later, later), else: payload

      # GitHub says which commit a question about a pull request is about.
      if options != [], do: Joseph.Needs.pull_requests(DateTime.utc_now(), named: message)

      stored = Map.new(payload, fn {key, value} -> {to_string(key), value} end)

      with :ok <- Joseph.Needs.askable(caller, stored) do
        Sessions.append_event(caller.id, %{
          type: "user_notified",
          sender: sender(caller),
          payload: payload
        })
      end
    end
  end

  # What puts the question in Later (`Joseph.Needs.later/4`). Only a
  # message with buttons is in the list at all.
  defp later(_caller, _options, nil, nil), do: {:ok, nil}

  defp later(_caller, [], _later, _default),
    do: {:error, "later and default are for a question: give reactions too. Nothing was sent."}

  defp later(caller, _options, later, default) do
    with {:error, message} <- Joseph.Needs.later(later, default, caller),
         do: {:error, message <> " Nothing was sent."}
  end

  # The earlier message a new one replaces: the number `notify_user` gave
  # for it, as a number or as text.
  defp replaced(_caller, nil), do: {:ok, nil}

  defp replaced(caller, seq) when is_binary(seq) do
    case Integer.parse(String.trim(seq)) do
      {number, ""} -> replaced(caller, number)
      _ -> replaced(caller, :invalid)
    end
  end

  defp replaced(caller, seq) do
    case is_integer(seq) && Sessions.get_event(caller.id, seq) do
      %{type: "user_notified"} ->
        {:ok, seq}

      _ ->
        {:error,
         "replaces must be the seq of an earlier message of yours in this conversation, " <>
           "and #{inspect(seq)} is not one. Nothing was sent."}
    end
  end

  @doc """
  Turns the scratch area of the task `id` into the named workspace `name`
  (see `Joseph.Workspaces.promote/2`). Returns `{:ok, workspace}`.
  """
  def promote_workspace(%Session{kind: "coordinator"}, id, name) do
    with {:ok, task} <- fetch_task(id) do
      case Workspaces.get(task.workspace_id) do
        nil -> {:error, :no_workspace}
        workspace -> Workspaces.promote(workspace, name)
      end
    end
  end

  ## Used by workers, about themselves

  @doc """
  Records a progress note on the caller's own log, where the web app shows
  the latest one on the task's card and page.

  What else happens depends on the task's progress level
  (`Joseph.Preferences.progress/1`). Under `important`, the default, and
  under `all`, a note with `important: true` is also sent upstream at once
  as a `task_progress` report, once for each note. Under `all` routine
  notes are passed on too, but in batches that the session server sends
  (`report_progress_batch/3`), so they never cost a turn each. Under `off`
  nothing is sent.
  """
  def report_progress(%Session{} = caller, message, details \\ nil, opts \\ []) do
    important? = opts[:important] == true
    level = caller.id |> Sessions.get_session() |> Preferences.progress()

    with {:ok, event} <-
           Sessions.append_event(caller.id, %{
             type: "progress",
             sender: sender(caller),
             payload: %{message: message, details: details, important: important?}
           }) do
      if important? and level != "off" do
        payload = %{message: message, details: details}
        key = "task_progress:#{caller.id}:#{event.seq}"
        notify_upstream(caller, "task_progress", payload, key)
      end

      {:ok, event}
    end
  end

  # A wait is looked at again within a day, so that no task sleeps for
  # longer than that with nobody aware of it.
  @wait_minutes 1..1440
  @wait_reason_limit 200

  @doc "The minutes a task may give `declare_wait/4`, as a range."
  def wait_minutes, do: @wait_minutes

  @doc """
  Records that the calling task waits for something that is not a person,
  such as a long backup: `reason`, a phrase that follows "Waits for", and
  in how many `minutes` the task looks again at the latest. `now` is for
  tests.

  When the task's turn ends it is idle with `attention: waiting`. Its card
  and page say what it waits for and until when. It is not among those that
  need a look, so it is not in the Needs you list, and gets no reminder to
  report. It is in no turn, so it holds no place among the tasks that run
  at once, and it keeps its workspace. The wait ends with the task's next
  turn, whoever starts it, or with its time, when the server has the task
  look again (`check_waits/1`). A turn that ends without a report, or a new
  wait, is a stop like any other, which Joseph hears of.

  Nobody is told of the wait until the task has waited for a day in all
  (`report_still_waiting/3`). While a question of the task's is open it is
  refused with `{:error, :question_open}`: the task then waits for a person,
  whatever it says here. A task at rest that is not waiting already is
  refused with `{:error, :stopped}`, so that a job it left in the background
  cannot take a failure or a stop out of sight.
  """
  def declare_wait(%Session{} = caller, reason, minutes, now \\ DateTime.utc_now()) do
    with {:ok, reason} <- wait_reason(reason),
         :ok <- if(minutes in @wait_minutes, do: :ok, else: {:error, :invalid_wait_minutes}) do
      until = DateTime.add(now, minutes, :minute)

      with {:ok, event} <- Sessions.declare_wait(caller.id, reason, until, meta(caller)),
           do: {:ok, Sessions.wait(event)}
    end
  end

  defp wait_reason(reason) do
    reason = if String.valid?(reason), do: reason |> String.split() |> Enum.join(" "), else: ""

    if reason != "" and String.length(reason) <= @wait_reason_limit,
      do: {:ok, reason},
      else: {:error, {:invalid_wait_reason, @wait_reason_limit}}
  end

  @doc """
  Has every task whose wait (`declare_wait/4`) is over at `now` look
  again, with a message from the server that starts its next turn.
  `Joseph.Messages.check/1` calls it each minute.
  """
  def check_waits(now \\ DateTime.utc_now()) do
    for id <- Sessions.with_waits() do
      try do
        Sessions.check_wait(id, now)
      catch
        kind, reason ->
          Logger.error(
            "The wait of #{id} could not be checked: " <>
              Joseph.Failure.describe(kind, reason, __STACKTRACE__)
          )
      end
    end

    :ok
  end

  @doc """
  Puts the calling session into `waiting_input` and passes the question
  upstream. Only Joseph contacts the user, so the question goes to
  the session that started the task, or to Joseph if there is none.

  A question stays open until something answers it and the task goes
  back to `running` (`Sessions.open_question/1`). Asked again while it is
  open, the same question writes nothing: an agent that did more work
  after asking sometimes repeats it before its turn ends (issue #226). A
  different question asked while one is open is recorded with
  `replaces_open_question: true`, and the report carries the same mark,
  so that Joseph can tell the user it replaces the earlier one.
  `Sessions.ask/3` makes the check and the record in one step in the
  session's process.

  The report has an idempotency key made from the question's event, and
  a repeat sends it again with that key to whoever is upstream now. The
  session that has it already takes nothing new, and one that never got
  it, because the report failed or Joseph's conversation was reset since,
  gets it then. A report that cannot be queued is tried again a few
  times, upstream looked up afresh each time, and then logged: a new
  conversation of Joseph's is told of every question still open
  (`report_open_questions/1`), so the task need not ask again.

  The question and its report are made under a lock of the task's own,
  so that the reports of two questions asked at once go upstream in the
  order the questions were recorded: Joseph never has a replaced question
  after the one that replaced it.

  The call succeeds once the question is recorded, whether or not a
  report could be queued.
  """
  def request_input(%Session{} = caller, question) do
    with_question_lock(caller.id, fn ->
      with {:ok, session, event, _asked_or_open} <-
             Sessions.ask(caller.id, question, meta(caller)) do
        report_question(session, event, event.payload)
        {:ok, session}
      end
    end)
  end

  @doc """
  Tells `coordinator`, a conversation of Joseph's that has just started,
  of every task that waits for an answer to a question (`request_input`)
  and reports to it: an `input_requested` report for each, with the key
  the task's own report had, so that the conversation is told once
  however the report and a repeat of the question fall. The question was
  asked before the conversation began, so the report does not say it
  replaces an earlier one, and it is stored text read back into a new
  context, so it is masked as data (`Joseph.Secrets.mask_data/2`), as
  `get_task` masks the event. A task whose upstream is another task still
  open is left to that task.

  `Joseph.Coordinator` calls it when it creates a conversation. Returns
  the number of reports queued.
  """
  def report_open_questions(%Session{kind: "coordinator", id: coordinator_id}) do
    [kinds: @task_kinds, status: "waiting_input"]
    |> Sessions.list_sessions()
    |> Enum.count(fn task ->
      with_question_lock(task.id, fn ->
        with %Session{} = task <- Sessions.get_session(task.id),
             %{} = event <- Sessions.open_question(task),
             %Session{id: ^coordinator_id} <- upstream(task) do
          payload =
            event.payload
            |> Map.drop(["replaces_open_question", :replaces_open_question])
            |> masked_payload()

          match?({:ok, _input}, report_question(task, event, payload))
        else
          _ -> false
        end
      end)
    end)
  end

  # A stored payload read back for a new context, masked as data, so
  # that a member's name says what its value is (`{"password": ...}`);
  # one that cannot be checked that way is withheld whole.
  defp masked_payload(payload) do
    case Secrets.mask_data(payload) do
      {:ok, masked} -> masked
      _ -> %{"withheld" => Handover.withheld()}
    end
  end

  # The key of the report of the question in `event`, the same whichever
  # way the report goes.
  defp question_key(session, event), do: "input_requested:#{session.id}:#{event.seq}"

  @report_tries 3

  defp report_question(session, event, payload, tries \\ @report_tries) do
    # The number the answer names (`send_to_task`).
    payload = payload |> Map.new() |> Map.put("question_seq", event.seq)

    case notify_upstream(session, "input_requested", payload, question_key(session, event)) do
      {:error, reason} when tries > 1 ->
        Logger.info(
          "The question of #{session.id} was not queued, trying again: #{Joseph.Failure.name(reason)}"
        )

        Process.sleep(report_retry_ms())
        report_question(session, event, payload, tries - 1)

      {:error, reason} = error ->
        Logger.warning(
          "The question of #{session.id} was not queued: #{Joseph.Failure.name(reason)}. " <>
            "Joseph's next conversation is told of it."
        )

        error

      other ->
        other
    end
  catch
    :exit, reason ->
      Logger.warning(
        "The question of #{session.id} was not queued: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )

      {:error, {:exit, reason}}
  end

  defp report_retry_ms,
    do: Application.get_env(:joseph, __MODULE__, [])[:report_retry_ms] || 100

  # Serialises the questions of one task and their reports. The lock is a
  # `:global` one on this node only, taken by the calling process, never
  # by a session's process, and nothing that holds it takes it again.
  defp with_question_lock(task_id, fun),
    do: :global.trans({{__MODULE__, :question, task_id}, self()}, fun, [node()], :infinity)

  @doc """
  Finishes the calling session with a summary of the same shape for every
  task: `:outcome`, `:changes`, `:artefacts` and `:needs_attention`.

  Each artefact is a string, or a map with `:path` and `:summary`. They
  go to the artefact store (`Joseph.Artefacts`) as the task completes,
  which copies the files among them into the vault before any scratch
  area is removed. The summary carries them as strings. Nothing is stored
  for a completion that is refused.

  `summary` may also carry `:pr_url`, the pull request the task opened. It
  is recorded on the session and goes into the report. Without one, the
  server asks `gh` whether the branch of a `repo` workspace has a pull
  request (`Joseph.Workspaces.pull_request/1`).

  A task in a `repo` workspace is checked for work that exists only in its
  worktree: changes that are not committed, and commits that are on no
  remote. Unless the policy's `workspaces.repo_finish` is `none`, the task
  is then not completed and the answer is
  `{:error, {:work_not_saved, details}}`, which tells the agent what to
  commit and push. So that an agent cannot get stuck, the task completes
  all the same, with the problem written into `:needs_attention` and
  `:work_at_risk` of the report, when:

    * `summary` has `:unpushed_reason`, the agent's word on why the work
      cannot be committed and pushed
    * everything is committed and the repository has no remote
    * git could not answer

  `summary` may carry `:widget_requests`, a list of widget requests
  (`Joseph.Widgets.Requests.prepare_all/2`). They are all checked once
  the worktree check has passed, and one that fails refuses the
  completion with `{:error, {:widget_requests, problems}}`, so the task
  can put it right. Those that pass are recorded in the task's log in the
  same call to its process that completes it (`commit_all/2`), so a
  completion that is refused records none and writes no feeder's data.
  The report carries their ids and summaries as `:widget_requests`, read
  once the task has closed, and a repeat of the call records nothing new.
  The report of a failure carries them too.

  Once that check has passed, the session server makes its own. The answer
  is `{:error, {:unread_input, inputs}}`, and the session stays as it was,
  when inputs arrived that the agent may not have read. The caller shows
  them to the agent and then says so (`Joseph.Sessions.refusal_sent/3`),
  after which a second call completes the task. Without that a second call
  is refused with them too, so an answer that never reached the agent
  cannot bury a message.
  """
  def complete_task(%Session{} = caller, summary) do
    case Sessions.get_session(caller.id) do
      # A repeated call after the session has finished does what the first
      # one left undone, if anything, and writes nothing else.
      %Session{status: "completed"} = session ->
        settle_again(session)

      # Nor does one that comes after it closed some other way, or after
      # the user archived it: the tools let a repeat through when they
      # read the task as completed, and the archive can come between.
      %Session{status: status} when status in @closed ->
        {:error, {:closed, status}}

      _ ->
        workspace = Workspaces.get(caller.workspace_id)

        with {:ok, given} <- given_pr_url(summary[:pr_url]),
             {:ok, at_risk} <- check_saved(caller, workspace, summary[:unpushed_reason]),
             {:ok, batch} <- Requests.prepare_all(caller, summary[:widget_requests]),
             pr_url = pr_url(caller, workspace, given),
             {:ok, _session} <- record_pr_url(caller, pr_url) do
          suggestions = List.wrap(summary[:memory_suggestions])
          summary = Map.take(summary, [:outcome, :changes, :artefacts, :needs_attention])
          artefacts = List.wrap(summary[:artefacts])

          summary =
            if Map.has_key?(summary, :artefacts),
              do: %{summary | artefacts: Enum.map(artefacts, &artefact_name/1)},
              else: summary

          payload =
            summary
            |> Map.put(:pr_url, pr_url)
            |> Map.put(:messages, Joseph.Messages.summary(caller.id))
            |> flag(at_risk)
            |> suggest(workspace, suggestions)

          finish(caller, "completed", "task_completed", payload, artefacts, batch)
        end
    end
  end

  # What a task on a repository suggests for the repository's memory goes
  # to Joseph with the repository's name. A task elsewhere has no
  # repository memory, so its suggestions are dropped.
  defp suggest(payload, %Workspace{type: "repo", repo: repo}, [_ | _] = suggestions),
    do: Map.merge(payload, %{memory_suggestions: suggestions, repo: repo})

  defp suggest(payload, _workspace, _suggestions), do: payload

  # The widget requests the task made in `complete_task`, which had no
  # report of their own, go to Joseph with the report that ends it: their
  # ids and summaries, never their data (`Joseph.Widgets.Requests`). So
  # does what it wrote as a widget's feeder, which Joseph has not been
  # told of. They are read once the task has closed, after which it can
  # make no more.
  @doc """
  Adds to the payload of the report that ends a task what the task asked
  of widgets and wrote to them. The session's process calls it in the
  transaction that closes the session.
  """
  def with_widgets(payload, caller) do
    payload =
      case Requests.for_report(caller.id) do
        [] -> payload
        requests -> Map.put(payload, :widget_requests, requests)
      end

    case Requests.applied_for_report(caller.id) do
      {[], _more} ->
        payload

      {applied, 0} ->
        Map.put(payload, :widgets_applied, applied)

      {applied, more} ->
        Map.merge(payload, %{widgets_applied: applied, widgets_applied_more: more})
    end
  end

  # A task on the direct lane pushes to the default branch and has no pull
  # request, whatever it says.
  defp pr_url(_caller, %Workspace{lane: "direct"}, _given), do: nil

  defp pr_url(caller, workspace, given),
    do: given || caller.pr_url || Workspaces.pull_request(workspace)

  defp artefact_name(%{} = artefact), do: artefact[:path] || artefact["path"]
  defp artefact_name(artefact), do: artefact

  @doc """
  Artefacts in the store, newest first: those of the task `id`, or of
  every task when `id` is `nil`.
  """
  def list_artefacts(nil), do: {:ok, Artefacts.list()}

  def list_artefacts(id) do
    with {:ok, task} <- fetch_task(id), do: {:ok, Artefacts.list(session_id: task.id)}
  end

  defp given_pr_url(url) when url in [nil, ""], do: {:ok, nil}

  defp given_pr_url(url) do
    case Workspaces.web_address(url) do
      nil -> {:error, {:invalid_pr_url, url}}
      url -> {:ok, url}
    end
  end

  defp record_pr_url(caller, nil), do: {:ok, caller}
  defp record_pr_url(caller, url), do: Sessions.set_pr_url(caller.id, url, meta(caller))

  # Work at risk goes first among what needs attention, and under a key of
  # its own so that it can be told apart from what the agent wrote.
  defp flag(payload, []), do: payload

  defp flag(payload, at_risk) do
    payload
    |> Map.update(:needs_attention, at_risk, &(at_risk ++ List.wrap(&1)))
    |> Map.put(:work_at_risk, at_risk)
  end

  # Returns `{:ok, notes}`, where the notes say what the worktree holds
  # that exists nowhere else, or refuses.
  defp check_saved(caller, workspace, reason) do
    case Workspaces.unsaved(workspace) do
      nil ->
        {:ok, []}

      {:ok, %{uncommitted: [], unpushed: 0}} ->
        {:ok, []}

      {:ok, unsaved} ->
        finish = Policy.repo_finish()
        reason = if is_binary(reason) and String.trim(reason) != "", do: String.trim(reason)

        cond do
          finish == "none" ->
            {:ok, at_risk(workspace, unsaved)}

          reason != nil ->
            {:ok,
             at_risk(workspace, unsaved) ++ ["The task's reason for leaving it so: #{reason}"]}

          unsaved.uncommitted == [] and not unsaved.remote? ->
            {:ok, at_risk(workspace, unsaved)}

          true ->
            refuse_completion(caller, workspace, unsaved, finish)
        end

      {:error, {:git, output}} ->
        {:ok,
         [
           "The server could not check #{workspace.path} for work that is not committed " <>
             "and pushed. git said: #{output}"
         ]}
    end
  end

  defp refuse_completion(caller, workspace, unsaved, finish) do
    Sessions.append_event(caller.id, %{
      type: "completion_refused",
      sender: sender(caller),
      payload: %{
        reason: "work_not_saved",
        uncommitted: length(unsaved.uncommitted),
        unpushed: unsaved.unpushed
      }
    })

    details =
      Map.merge(unsaved, %{
        path: workspace.path,
        branch: workspace.branch,
        lane: workspace.lane || "branch",
        finish: finish
      })

    # The direct lane works in the listed checkout, whose remote need not
    # be called origin.
    details =
      if workspace.lane == "direct",
        do: Map.put(details, :remote, Workspaces.remote_name(workspace)),
        else: details

    {:error, {:work_not_saved, details}}
  end

  defp at_risk(workspace, unsaved) do
    uncommitted =
      case unsaved.uncommitted do
        [] ->
          []

        files ->
          [
            "#{count(files, "file")} in #{workspace.path} #{has(files)} changes that are " <>
              "not committed, and nothing else has them: #{some(files)}"
          ]
      end

    unpushed =
      cond do
        unsaved.unpushed == 0 ->
          []

        unsaved.remote? ->
          [
            "#{count(unsaved.unpushed, "commit")} on the branch #{workspace.branch} " <>
              "#{has(unsaved.unpushed)} not been pushed, and only this machine has them."
          ]

        true ->
          [
            "#{count(unsaved.unpushed, "commit")} on the branch #{workspace.branch} " <>
              "#{has(unsaved.unpushed)} not been pushed, because the repository has no " <>
              "remote. Only this machine has them."
          ]
      end

    uncommitted ++ unpushed
  end

  @doc "`3 files`, `1 commit`: a count, or the length of a list, with its noun."
  def count(list, noun) when is_list(list), do: count(length(list), noun)
  def count(1, noun), do: "1 #{noun}"
  def count(n, noun), do: "#{n} #{noun}s"

  defp has(list) when is_list(list), do: has(length(list))
  defp has(1), do: "has"
  defp has(_n), do: "have"

  @doc "The first few of `files`, and how many more there are."
  def some(files) do
    case Enum.split(files, 10) do
      {shown, []} -> Enum.join(shown, ", ")
      {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
    end
  end

  @doc """
  Ends the calling session as failed, for `reason`. The pull request of
  its branch is recorded first, as `complete_task/2` records it, so that
  one a failed task left open is in the "Needs you" list.
  """
  def fail_task(%Session{} = caller, reason) do
    Sessions.note_pull_request(caller.id)
    payload = %{reason: reason, messages: Joseph.Messages.summary(caller.id)}
    finish(caller, "failed", "task_failed", payload, [])
  end

  @doc """
  Tells Joseph of a widget request the task made
  (`Joseph.Widgets.Requests`), whoever started the task, since only
  Joseph decides them. `payload` holds the request's id and summary,
  never its data. Returns `:ok`, or `{:error, reason}` when the report
  could not be queued, for the task to be told.
  """
  def report_widget_request(%Session{} = session, %{request: id} = payload) do
    case coordinator_other_than(session) do
      %Session{} = joseph ->
        case notify(joseph, session, "widget_request", payload, "widget_request:#{id}") do
          {:ok, _input} -> :ok
          {:error, reason} -> {:error, reason}
        end

      nil ->
        {:error, :no_joseph}
    end
  end

  @doc """
  Tells the session upstream of `session` that its agent's turn ended
  without `request_input`, `complete_task` or `fail_task`, after the
  server had reminded it once. `payload` has `:last_message`, the last
  thing the agent wrote where the harness gives it, `:earlier_message`,
  what it wrote before the reminder if that was something else, and
  `:times`, how often this task has been reported so. `seq` is the number
  of the event that recorded the stop, which makes the report one of a
  kind.
  """
  def report_stopped(%Session{} = session, payload, seq) do
    notify_upstream(session, "stopped_without_report", payload, "stopped:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that the task has been waiting,
  with `declare_wait/4`, for `payload.hours` in all since the last such
  report, or since it started. `payload` also has the `:reason` and the
  `:until` of the wait it is in. `seq` is the number of the event that
  recorded it.
  """
  def report_still_waiting(%Session{} = session, payload, seq) do
    notify_upstream(session, "task_still_waiting", payload, "waiting:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that the session is in a turn
  and has shown no sign of life since `payload.quiet_since`.
  """
  def report_stalled(%Session{} = session, payload, seq) do
    notify_upstream(session, "task_stalled", payload, "stalled:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that its agent made a call to a
  connector that the person did not allow as it was made. `payload` has
  `:tool`, `:fault` and `:failed` (`Joseph.Tasks.SentCheck`), and `seq` is
  the number of the event that recorded it.
  """
  def report_unapproved(%Session{} = session, payload, seq) do
    notify_upstream(session, "unapproved_call", payload, "unapproved:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that a message was typed into the
  task's terminal and that nobody knows whether it arrived. The task gets
  nothing more until the user chooses on its page
  (`Joseph.Sessions.resolve_input/4`). `seq` is the number of the event
  that said so.
  """
  def report_unconfirmed(%Session{} = session, input, seq) do
    payload = told_input(session, input)
    notify_upstream(session, "input_unconfirmed", payload, "unconfirmed:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that a message, or the start of
  the task, has been held back for a while and is still tried. `payload`
  has `:reason` and `:minutes`. It is told once for each message.
  """
  def report_waiting(%Session{} = session, input, payload) do
    payload = Map.merge(payload, told_input(session, input))
    key = "waiting:#{session.id}:#{payload.input_seq}"
    notify_upstream(session, "input_waiting", payload, key)
    :ok
  end

  # What the session upstream is told of an input: its text as it is when
  # that session sent it, and masked otherwise.
  defp told_input(_session, nil), do: %{}

  defp told_input(session, input) do
    target = upstream(session)
    fields = %{sender: input.sender, body: input.body}

    fields =
      if target && input.sender == sender(target),
        do: fields,
        else: Secrets.masked_strings(fields)

    Map.put(fields, :input_seq, input.seq)
  end

  @doc """
  Tells the session upstream of `session` that the task is busy in a long
  turn and has written no progress note, even after the server reminded
  it to. `payload` has `:quiet_since`, when the last note was written or
  the turn began, `:minutes` since then, `:reminded_at` and `:last_note`.
  `seq` is the number of the reminder event, so each reminder leads to
  one report at most.
  """
  def report_no_progress(%Session{} = session, payload, seq) do
    payload = Map.update(payload, :last_note, nil, &Secrets.masked_strings/1)
    notify_upstream(session, "task_no_progress", payload, "task_no_progress:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Passes on the routine progress notes of a task whose progress level is
  `all`, in one `task_progress_batch` report. `notes` is a list of maps
  with `:message` and `:at`, oldest first, and `seq` the number of the
  last note in it. The notes are read back from the log, after their
  turn and maybe after the conversation they were written in has ended,
  so each message is masked (`Joseph.Secrets`).
  """
  def report_progress_batch(%Session{} = session, notes, seq) do
    notify_upstream(
      session,
      "task_progress_batch",
      %{notes: Secrets.masked_strings(notes)},
      "task_progress_batch:#{session.id}:#{seq}"
    )

    :ok
  end

  @doc """
  Tells the session upstream of `session` that its agent's turn ended in
  an error, which left the session idle with nothing reported. `payload`
  has `:error`, the harness's name for the kind of error, `:message`, its
  text, and `:times`, how often this task has been reported so.
  """
  def report_turn_failed(%Session{} = session, payload, seq) do
    notify_upstream(session, "turn_failed", payload, "turn_failed:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that its agent stopped in the
  middle of a turn because the machine or the terminal server did, and that
  the task is idle and waits for a message. `turn` is the number of the
  event that began the turn, so it is told once for each turn.
  """
  def report_interrupted(%Session{} = session, turn) do
    payload = %{
      message:
        "The task was interrupted: its agent stopped in the middle of a turn, as happens " <>
          "when the machine restarts. The task has not failed. It is idle, keeps its " <>
          "conversation, and does nothing more until it gets a message."
    }

    notify_upstream(session, "task_interrupted", payload, "interrupted:#{session.id}:#{turn}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that its agent is in a turn and
  waiting at a prompt in its terminal that nobody has been asked to
  answer. `payload` has `:kind`, the harness's name for the prompt,
  `:message`, what the harness said about it, and `:screen`, the last
  lines on the agent's screen.
  """
  def report_blocked(%Session{} = session, payload, seq) do
    notify_upstream(session, "task_blocked", payload, "blocked:#{session.id}:#{seq}")
    :ok
  end

  @doc """
  When the task last showed a sign of life: the later of its last event
  and, for a task in a turn whose harness can say, the last time its
  terminal showed anything new.
  """
  def last_activity_at(%Session{} = task) do
    output = if task.status in ["starting", "running"], do: Harness.last_output(task)

    [Sessions.last_event_at(task.id), output]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc """
  Tells the session upstream of `session` that `inputs` never reached its
  agent, because the session failed or was cancelled (`reason`) first. The
  report names each input, with who sent it, so the receiver can send it
  somewhere else or tell the user.

  Nothing is sent when the session upstream is `except`, the sender who
  cancelled the session and so knows already. Joseph's session has nobody
  upstream of it.

  An input goes back as written only to the session that sent it. Any
  other input, such as the user's message to the task or one a closed
  conversation of Joseph's sent before a reset, is stored text that may
  now reach another context, so its body, sender and key are masked
  (`Joseph.Secrets`).

  Returns `:ok`, or `{:error, reason}` as `report_end/3` does. Only
  `Joseph.Tasks.Endings` calls it, and tries again after an error.
  """
  def report_undelivered(%Session{} = session, inputs, reason, except) do
    seqs = Enum.map_join(inputs, ",", & &1.seq)
    key = "undelivered:#{session.id}:#{seqs}"

    result =
      deliver_once(upstream(session), session, key, except, fn target ->
        payload = %{
          reason: reason,
          inputs:
            for input <- inputs do
              fields = %{
                sender: input.sender,
                body: input.body,
                idempotency_key: input.idempotency_key
              }

              fields =
                if input.sender == sender(target),
                  do: fields,
                  else: Secrets.masked_strings(fields)

              # `sent` and `unconfirmed` inputs may have been read.
              Map.merge(fields, %{seq: input.seq, was: input.state})
            end
        }

        notify(target, session, "input_undelivered", payload, key)
      end)

    # The peers whose messages were among them are told as well. Their
    # messages are marked undelivered here and now. This often runs in the
    # session's own process, and a peer closing at the same moment could be
    # calling it, so the notices go from a process of their own; the watch
    # sends any that a restart lost (`Joseph.Messages.check/1`).
    Joseph.Messages.mark_undelivered(session, inputs)

    Task.Supervisor.start_child(Joseph.Messages.TaskSupervisor, fn ->
      Joseph.Messages.report_undelivered(session.id, reason)
    end)

    result
  end

  @doc """
  Sends Joseph a report about `session` of a kind that is for Joseph
  whoever started the task: those of `Joseph.Messages`, such as
  `chain_paused` and `peer_no_reply`, which only Joseph can act on.
  Returns what `Joseph.Sessions.send_input/2` returns, or
  `{:error, :no_joseph}`.
  """
  def report_to_joseph(%Session{} = session, type, payload, key) do
    case coordinator_other_than(session) do
      %Session{} = joseph -> notify(joseph, session, type, payload, key)
      nil -> {:error, :no_joseph}
    end
  end

  defp finish(caller, status, type, payload, artefacts, batch \\ []) do
    case Sessions.get_session(caller.id) do
      %Session{status: ^status} = session -> settle_again(session)
      _ -> do_finish(caller, status, type, payload, artefacts, batch)
    end
  end

  # The task has ended, so the answer is that it has. What cannot be done
  # now stays written down and is tried again (`Joseph.Tasks.Endings`).
  defp settle_again(session) do
    Endings.settle(session.id, 3)
    {:ok, session}
  end

  # The session's process closes the task, writes the event and writes
  # down the artefacts and the report it owes, all in one transaction, and
  # they are then seen to here. The widget requests of `complete_task` are
  # recorded with them, and what the report says of widgets is read once
  # the task has closed.
  defp do_finish(caller, status, type, payload, artefacts, batch) do
    ending = %{
      type: type,
      sender: sender(caller),
      payload: payload,
      artefacts: artefacts,
      before: if(batch != [], do: fn -> Requests.commit_all(caller, batch) end)
    }

    with {:ok, session} <- Sessions.finish(caller.id, status, meta(caller), ending) do
      settle_again(session)
    end
  end

  @doc """
  Sends the report that ends `session` upstream: `type` is
  `task_completed` or `task_failed`. When the session upstream is not
  Joseph, the widget requests and feeder writes in the report go to Joseph
  as well, in a report of their own, since nobody else can decide them.
  With no conversation of Joseph's to take that one, it stays owed, also
  when the session upstream has had its report.

  A report that any session was sent already is not sent again. Returns
  `:ok`, `{:error, :nobody_upstream}`, or `{:error, reason}` when a report
  could not be queued. Only `Joseph.Tasks.Endings` calls it, and tries
  again after an error.
  """
  def report_end(%Session{} = session, type, payload) do
    upstream = upstream(session)
    joseph = coordinator_other_than(session)
    key = "#{type}:#{session.id}"

    sent = deliver_once(upstream, session, key, &notify(&1, session, type, payload, key))
    widgets = Map.take(payload, ~w(widget_requests widgets_applied widgets_applied_more))

    # Nothing more is due when the report itself brought them to Joseph, in
    # whichever conversation, or is still to. The session that had it is not
    # always the one upstream now, which can have closed since.
    to_joseph? = upstream != nil and joseph != nil and upstream.id == joseph.id

    with_report? =
      (to_joseph? and sent != :ok) or Sessions.sent?(sender(session), key, kind: "coordinator")

    if widgets != %{} and not with_report? do
      key = "widget_requests:#{session.id}"

      told =
        deliver_once(joseph, session, key, &notify(&1, session, "widget_requests", widgets, key))

      with :ok <- sent, do: told
    else
      sent
    end
  end

  # A key keeps a report from being queued twice in one session. The
  # session upstream can be another one the next time, after a reset, so
  # the inputs of every session are looked at.
  defp deliver_once(target, session, key, except \\ nil, send) do
    cond do
      Sessions.sent?(sender(session), key) ->
        :ok

      target == nil ->
        {:error, :nobody_upstream}

      sender(target) == except ->
        :ok

      true ->
        with {:ok, _input} <- send.(target), do: :ok
    end
  end

  # Reports upstream by queueing an input, so the receiving session reads it
  # on its next turn like any other message.
  defp notify_upstream(session, type, payload, idempotency_key) do
    with %Session{} = target <- upstream(session) do
      notify(target, session, type, payload, idempotency_key)
    end
  end

  # The report is JSON on one line, and a field with nothing in it (null,
  # or an empty list) is left out: every report adds to the context of the
  # agent upstream for as long as its conversation lasts, and the
  # indentation and the empty fields told it nothing. The task's name is
  # masked as `get_task` masks it: Joseph gave it in an earlier
  # conversation, perhaps, and a report about an older task goes to a new
  # one after a reset.
  defp notify(target, session, type, payload, idempotency_key) do
    body =
      Jason.encode!(%{
        type: type,
        task: %{id: session.id, name: Secrets.masked_strings(session.name)},
        payload: Map.reject(payload, fn {_key, value} -> value in [nil, []] end)
      })

    Sessions.send_input(target.id, %{
      body: body,
      sender: sender(session),
      idempotency_key: idempotency_key
    })
  end

  defp upstream(session) do
    parent = session.parent_id && Sessions.get_session(session.parent_id)

    cond do
      parent && not Session.closed?(parent) -> parent
      true -> coordinator_other_than(session)
    end
  end

  defp coordinator_other_than(session) do
    case Sessions.coordinator() do
      %Session{id: id} = coordinator when id != session.id ->
        if Session.closed?(coordinator), do: nil, else: coordinator

      _ ->
        nil
    end
  end

  defp fetch_task(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Session{kind: kind} = task when kind in @task_kinds <- Sessions.get_session(id) do
      {:ok, task}
    else
      _ -> {:error, :not_found}
    end
  end

  defp sender(%Session{id: id}), do: "session/" <> id

  defp meta(caller, opts \\ %{}) do
    %{sender: sender(caller), reason: opts[:reason], idempotency_key: opts[:idempotency_key]}
  end
end
