defmodule Joseph.Tasks do
  @moduledoc """
  The task operations behind the MCP tools of the same names.

  A task is a worker or long-running session. The coordinator session is
  never a task, so these functions cannot be pointed at it.

  Every function takes the calling session first. The caller is recorded as
  the sender of whatever the call writes.

  `start_task/2` does not apply the delegation policy yet (`reuse`,
  `when_busy`, `max_concurrent`); it always creates a new session, and
  refuses a `repo` workspace that another session is working in.
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @task_kinds ~w(worker long-running)

  # Until the policy engine reads `delegation.default_harness`.
  @default_harness "claude-code"

  # Until the policy engine reads `workspaces.default`.
  @default_workspace %{type: "scratch"}

  @recent_events 20

  ## Used by the coordinator and `ops`

  @doc """
  Creates a worker session in its workspace, queues `brief` as its first
  input and starts its agent. Only harnesses with a registered adapter are
  accepted.

  `:workspace` is `%{type: "scratch"}` (the default) or
  `%{type: "repo", repo: name}` with an optional `:branch`; see
  `Joseph.Workspaces.create/2`. A `repo` workspace that a session is
  working in returns `{:error, {:workspace_in_use, session_id}}`.
  """
  def start_task(%Session{} = caller, %{brief: brief} = attrs) do
    session_attrs = %{
      kind: "worker",
      name: attrs[:name],
      harness: attrs[:harness] || @default_harness,
      parent_id: caller.id,
      origin: sender(caller)
    }

    with :ok <- check_harness(session_attrs.harness),
         {:ok, workspace} <- workspace(attrs[:workspace] || @default_workspace, attrs[:name]),
         {:ok, task} <- create_in(workspace, session_attrs),
         {:ok, _input} <- Sessions.send_input(task.id, %{body: brief, sender: sender(caller)}) do
      Sessions.start(task.id, meta(caller))
    end
  end

  defp workspace(spec, name) do
    with {:ok, workspace} <- Workspaces.create(spec, name: name) do
      case Workspaces.active_session(workspace) do
        nil -> {:ok, workspace}
        %Session{id: id} -> {:error, {:workspace_in_use, id}}
      end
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
  """
  def complete_task(%Session{} = caller, summary) do
    summary = Map.take(summary, [:outcome, :changes, :artefacts, :needs_attention])
    finish(caller, "completed", "task_completed", summary)
  end

  def fail_task(%Session{} = caller, reason) do
    finish(caller, "failed", "task_failed", %{reason: reason})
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

  defp check_harness(name) do
    case Joseph.Harness.fetch(name) do
      {:ok, _adapter} -> :ok
      :error -> {:error, {:unknown_harness, name}}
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
