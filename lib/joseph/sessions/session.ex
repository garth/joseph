defmodule Joseph.Sessions.Session do
  @moduledoc """
  The registry row for a session.

  Joseph, worker tasks and long-running sessions such as `ops` all
  use this schema. The row is a projection of the session's event log, kept
  up to date in the same transaction as each event.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(coordinator worker long-running)
  @progress_levels ~w(off important all)
  @statuses ~w(queued starting running waiting_input idle completed failed cancelled archived)
  @closed ~w(completed failed cancelled archived)

  @transitions %{
    "queued" => ~w(starting cancelled failed),
    "starting" => ~w(running idle failed cancelled),
    "running" => ~w(idle waiting_input completed failed cancelled),
    "waiting_input" => ~w(running completed failed cancelled),
    "idle" => ~w(running completed failed cancelled),
    "completed" => ~w(archived),
    "failed" => ~w(archived),
    "cancelled" => ~w(archived),
    "archived" => []
  }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "sessions" do
    field :kind, :string
    field :name, :string
    field :status, :string, default: "queued"
    field :harness, :string
    # What the session was launched with. `nil` leaves it to the harness.
    field :model, :string
    field :effort, :string
    # What the harness last said it was running with, where it says.
    field :model_in_use, :string
    field :effort_in_use, :string
    field :native_session_id, :string
    field :container_id, :string
    field :workspace_id, :binary_id
    # The task branch the session asked for, when its workspace is a
    # worktree on one (`Joseph.Workspaces.task_branch/1`). The worktree's
    # row can come to name another branch while the session waits to start.
    field :branch, :string
    field :parent_id, :binary_id
    field :origin, :string, default: "user"
    field :priority, :integer, default: 0
    field :config_version, :string
    # The pull request the task opened for its branch, if it opened one.
    field :pr_url, :string
    # How much the session upstream hears of the task's progress notes:
    # `off`, `important` or `all`. `nil` follows the user's setting
    # (`Joseph.Preferences.progress/0`).
    field :progress, :string
    # Why the session needs someone to look at it, if it does:
    # `stopped_without_report` for a worker whose turn ended with nothing
    # said through the task tools, `turn_failed` for one whose turn ended
    # in an error, `blocked` for one whose agent waits at a prompt in its
    # terminal, `stalled` for a session in a turn whose agent shows no
    # sign of life, `awaiting_peer` for an idle worker that waits for a
    # peer's reply (`Joseph.Messages`), `waiting` for one that waits for
    # something it named that is not a person, until a time it gave
    # (`Joseph.Tasks.declare_wait/4`), `peer_no_reply` for one whose
    # reply did not come in time, `message_unconfirmed` for one with a
    # message that may or may not have arrived, `message_waiting` for one
    # that has not been able to take a message, or to start, for a while.
    # Any change of status clears it, except `message_unconfirmed`, which
    # stays until somebody chooses.
    field :attention, :string
    # The harness whose usage limit the task waits for, and when it is
    # tried again, once that is known (`Joseph.Tasks.Resets`): an idle task
    # whose turn stopped on the limit, or a queued one that was asked to
    # start after the reset. Any change of status clears both.
    field :wait_for, :string
    field :wait_until, :utc_datetime_usec
    # When the server let the task go after the reset. It stays until the
    # turn that follows is over, which is when the task is next `idle` or
    # closed, and while it is there the task counts as busy with the new
    # allowance (`Joseph.Tasks.Resets.busy?/2`).
    field :wait_released_at, :utc_datetime_usec
    # When the session left `queued` for `starting`, and when it became
    # `completed`, `failed` or `cancelled`. A session that closed in the
    # queue has an end and no start. Archiving changes neither.
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    # When the grace period of an archived session's files ended and the
    # clean-up took them over (`Joseph.Sessions.Cleanup`). `nil` while they
    # are kept, after which an unarchive no longer brings them back.
    # `files_removed_at` is when they were found gone; until then the sweep
    # tries again, as it does while another task still uses the workspace
    # or a worktree holds work that is not committed. Archiving again sets
    # both back to `nil` unless the files are gone; unarchiving leaves them.
    field :cleaned_up_at, :utc_datetime_usec
    field :files_removed_at, :utc_datetime_usec
    # Whether the session's agent runs in the sandbox (`Joseph.Sandbox`).
    # Set before its first start, from the policy as it is then, and never
    # taken back: an agent is resumed the way it was started.
    field :sandbox, :boolean, default: false
    # The setting that decided it, in or out, on a server that has a
    # sandbox, for the mark on the task's card.
    field :sandbox_rule, :string
    # The number of a conversation of Joseph's (kind `coordinator`), from
    # 1, given when it is created (`Joseph.Sessions.create_session/1`), so
    # that the order of the conversations never depends on the clock.
    # `nil` for every other session.
    field :conversation, :integer
    # When the turn the session is in began, as the server sets it on the
    # session it passes with a signal to the harness (see
    # `Joseph.Sessions.turn_started_at/1`). Not stored.
    field :turn_started_at, :utc_datetime_usec, virtual: true

    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end

  def kinds, do: @kinds

  @doc "How much the session upstream may hear of a task's progress notes."
  def progress_levels, do: @progress_levels
  def statuses, do: @statuses

  @doc "Statuses in which a session takes no further input."
  def closed_statuses, do: @closed

  def closed?(%__MODULE__{status: status}), do: status in @closed

  @doc """
  How long the session has run, in whole seconds: from its start to its
  end, or to `now` while it is open. This is time on the clock, so time
  spent waiting for input or idle counts. `nil` for a session that never
  started.
  """
  def duration(session, now \\ DateTime.utc_now())
  def duration(%__MODULE__{started_at: nil}, _now), do: nil

  def duration(%__MODULE__{started_at: started, ended_at: ended}, now),
    do: max(DateTime.diff(ended || now, started), 0)

  @doc """
  How long the session waited in the queue before it started, in whole
  seconds. `nil` for a session that never started.
  """
  def queued_for(%__MODULE__{started_at: nil}), do: nil

  def queued_for(%__MODULE__{started_at: started, created_at: created}),
    do: max(DateTime.diff(started, created), 0)

  @doc "Whether a session may move from status `from` to status `to`."
  def transition_allowed?(from, to), do: to in Map.get(@transitions, from, [])

  def create_changeset(session, attrs) do
    session
    |> cast(attrs, [
      :kind,
      :name,
      :harness,
      :model,
      :effort,
      :workspace_id,
      :branch,
      :parent_id,
      :origin,
      :priority,
      :config_version,
      :progress,
      :wait_for,
      :wait_until,
      :sandbox,
      :sandbox_rule
    ])
    |> validate_required([:kind, :origin])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:progress, @progress_levels)
  end
end
