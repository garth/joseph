defmodule Joseph.Tasks do
  @moduledoc """
  The task operations behind the MCP tools of the same names.

  A task is a worker or long-running session. The coordinator session is
  never a task, so these functions cannot be pointed at it.

  Every function takes the calling session first. The caller is recorded as
  the sender of whatever the call writes.

  A request for a task goes through the delegation policy
  (`Joseph.Policy`), which decides whether it becomes a new session, waits,
  or joins a session that is already working in the same workspace.
  """

  alias Joseph.Harness
  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks.Dispatcher
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @task_kinds ~w(worker long-running)

  @recent_events 20

  ## Used by the coordinator and `ops`

  @doc """
  Asks for a task, and lets the delegation policy decide what that does.

  `attrs` takes `:brief`, and optionally `:name`, `:harness`, `:model`,
  `:effort`, `:priority` and `:workspace`: `%{type: "scratch"}` or
  `%{type: "repo", repo: name}` with an optional `:branch` (see
  `Joseph.Workspaces.create/2`). Harness and workspace default to what the
  policy says. So do model and effort, when the harness is the policy's
  default one; `"default"` for either leaves it to the harness. A model or
  effort the harness does not take is an error, and nothing is created.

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
    with {:ok, policy} <- Policy.load(),
         settings = settings(attrs, policy),
         :ok <- Harness.check(settings.harness, settings.model, settings.effort),
         spec = attrs[:workspace] || %{type: policy.default_workspace},
         {:ok, workspace} <-
           Workspaces.create(spec, name: attrs[:name], scratch_ttl: policy.scratch_ttl) do
      occupant = Workspaces.active_session(workspace)

      case decide(policy, occupant, asked(attrs)) do
        {:join, rule} ->
          with {:ok, input} <-
                 Sessions.send_input(occupant.id, %{body: brief, sender: sender(caller)}),
               {:ok, result} <- decided(caller, occupant, policy, "joined", rule) do
            {:ok, Map.put(result, :input, input)}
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
            origin: sender(caller),
            priority: attrs[:priority] || 0,
            config_version: policy.version
          }

          with {:ok, task} <- create_in(workspace, session_attrs),
               {:ok, _input} <-
                 Sessions.send_input(task.id, %{body: brief, sender: sender(caller)}) do
            :ok = Dispatcher.dispatch()
            started_or_queued(caller, Sessions.get_session(task.id), policy, rule)
          end
      end
    end
  end

  # What a new session is launched with: what the request names, and for
  # the rest the policy's defaults. The policy's default model and effort
  # belong to its default harness, so they are not carried over to another.
  # A request that says `default` gets the harness's own choice.
  defp settings(attrs, policy) do
    harness = attrs[:harness] || policy.default_harness
    defaults? = harness == policy.default_harness

    %{
      harness: harness,
      model: choose(attrs, :model, defaults? && policy.default_model),
      effort: choose(attrs, :effort, defaults? && policy.default_effort)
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
  defp create_in(%Workspace{} = workspace, session_attrs) do
    with {:error, reason} <-
           Sessions.create_session(Map.put(session_attrs, :workspace_id, workspace.id)) do
      Workspaces.release(workspace)
      {:error, reason}
    end
  end

  @doc "Lists tasks, oldest first. Options: `:status` and `:include_archived`."
  def list_tasks(opts \\ []) do
    opts |> Keyword.put(:kinds, @task_kinds) |> Sessions.list_sessions()
  end

  @doc "Fetches a task with its most recent events."
  def get_task(id, opts \\ []) do
    with {:ok, task} <- fetch_task(id) do
      events = Sessions.recent_events(task.id, opts[:events] || @recent_events)
      {:ok, task, events}
    end
  end

  @doc """
  Sends `body` to a task as input. Returns the input, whose `state` says
  how far it has got: `delivered` to an agent that was waiting, `sent` to
  one in the middle of a turn, or `queued` until the agent can take it.

  Whatever the state, the input is not dropped: the task cannot complete
  without its agent being shown it, and if the task fails or is cancelled
  first, the session upstream of it gets an `input_undelivered` report.
  A repeat with the same `:idempotency_key` sends nothing and returns the
  input as it is now.
  """
  def send_to_task(%Session{} = caller, id, body, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.send_input(task.id, %{
        body: body,
        sender: sender(caller),
        idempotency_key: opts[:idempotency_key]
      })
    end
  end

  def cancel_task(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.cancel(task.id, meta(caller, opts))
    end
  end

  def archive_task(%Session{} = caller, id, opts \\ %{}) do
    with {:ok, task} <- fetch_task(id) do
      Sessions.archive(task.id, meta(caller, opts))
    end
  end

  ## Used by the coordinator alone

  @doc """
  Records `message` for the user as a `user_notified` event in the
  coordinator's log. Only the coordinator contacts the user.
  """
  def notify_user(%Session{kind: "coordinator"} = caller, message) when is_binary(message) do
    Sessions.append_event(caller.id, %{
      type: "user_notified",
      sender: sender(caller),
      payload: %{message: message}
    })
  end

  ## Used by workers, about themselves

  def report_progress(%Session{} = caller, message, details \\ nil) do
    Sessions.append_event(caller.id, %{
      type: "progress",
      sender: sender(caller),
      payload: %{message: message, details: details}
    })
  end

  @doc """
  Puts the calling session into `waiting_input` and passes the question
  upstream. Only the coordinator contacts the user, so the question goes to
  the session that started the task, or to the coordinator if there is none.
  """
  def request_input(%Session{} = caller, question) do
    with {:ok, session} <- Sessions.set_status(caller.id, "waiting_input", meta(caller)),
         {:ok, _event} <-
           Sessions.append_event(caller.id, %{
             type: "input_requested",
             sender: sender(caller),
             payload: %{question: question}
           }) do
      notify_upstream(session, "input_requested", %{question: question}, nil)
      {:ok, session}
    end
  end

  @doc """
  Finishes the calling session with a summary of the same shape for every
  task: `:outcome`, `:changes`, `:artefacts` and `:needs_attention`.

  Returns `{:error, {:unread_input, inputs}}`, and leaves the session as it
  was, when inputs arrived that the agent may not have read. The caller
  shows them to the agent, after which they count as delivered and a
  second call completes the task.
  """
  def complete_task(%Session{} = caller, summary) do
    summary = Map.take(summary, [:outcome, :changes, :artefacts, :needs_attention])
    finish(caller, "completed", "task_completed", summary)
  end

  def fail_task(%Session{} = caller, reason) do
    finish(caller, "failed", "task_failed", %{reason: reason})
  end

  @doc """
  Tells the session upstream of `session` that the server has failed it,
  for a failure the agent could not report itself.
  """
  def report_failure(%Session{} = session, reason) do
    notify_upstream(session, "task_failed", %{reason: reason}, "task_failed:#{session.id}")
    :ok
  end

  @doc """
  Tells the session upstream of `session` that `inputs` never reached its
  agent, because the session failed or was cancelled (`reason`) first. The
  report names each input, with who sent it, so the receiver can send it
  somewhere else or tell the user.

  Nothing is sent when the session upstream is `except`, the sender who
  cancelled the session and so knows already. A coordinator has nobody
  upstream of it.
  """
  def report_undelivered(session, inputs, reason, except \\ nil)
  def report_undelivered(_session, [], _reason, _except), do: :ok

  def report_undelivered(%Session{} = session, inputs, reason, except) do
    with %Session{} = target <- upstream(session),
         true <- sender(target) != except do
      payload = %{
        reason: reason,
        inputs:
          for input <- inputs do
            %{
              seq: input.seq,
              sender: input.sender,
              body: input.body,
              idempotency_key: input.idempotency_key,
              # `sent` inputs were typed into the session and may have been read.
              was: input.state
            }
          end
      }

      seqs = Enum.map_join(inputs, ",", & &1.seq)
      notify(target, session, "input_undelivered", payload, "undelivered:#{session.id}:#{seqs}")
    end

    :ok
  end

  defp finish(caller, status, type, payload) do
    case Sessions.get_session(caller.id) do
      # A repeated call after the session has finished writes nothing.
      %Session{status: ^status} = session -> {:ok, session}
      _ -> do_finish(caller, status, type, payload)
    end
  end

  defp do_finish(caller, status, type, payload) do
    with {:ok, session} <- Sessions.set_status(caller.id, status, meta(caller)),
         {:ok, _event} <-
           Sessions.append_event(caller.id, %{
             type: type,
             sender: sender(caller),
             payload: payload
           }) do
      notify_upstream(session, type, payload, "#{type}:#{session.id}")
      {:ok, session}
    end
  end

  # Reports upstream by queueing an input, so the receiving session reads it
  # on its next turn like any other message.
  defp notify_upstream(session, type, payload, idempotency_key) do
    with %Session{} = target <- upstream(session) do
      notify(target, session, type, payload, idempotency_key)
    end
  end

  defp notify(target, session, type, payload, idempotency_key) do
    body =
      Jason.encode!(
        %{type: type, task: %{id: session.id, name: session.name}, payload: payload},
        pretty: true
      )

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
