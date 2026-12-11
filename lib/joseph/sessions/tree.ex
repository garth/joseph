defmodule Joseph.Sessions.Tree do
  @moduledoc """
  The supervision tree of the session processes.

  Its children, in the order they start:

    1. `Joseph.Sessions.Registry`, where each session's process is found
       by its ID.
    2. `Joseph.Sessions.TaskSupervisor`, for the work `Joseph.Sessions.CrashBudget`
       does outside its own process.
    3. `Joseph.Sessions.CrashBudget`, which counts each session's crashes
       and stops one that keeps crashing.
    4. `Joseph.Sessions.Supervisor`, the `DynamicSupervisor` of the
       session processes. Every session is started through the crash
       budget (`Joseph.Sessions.CrashBudget.session_spec/1`).
    5. `Joseph.Sessions.Resumer`, which starts the processes of the
       sessions that are open.

  The strategy is `:rest_for_one`: when a child stops, every child after
  it is started again too. So whenever the session supervisor is started
  again, the resumer is as well, and the open sessions come back without
  anything having to call them. The crash budget comes before the session
  supervisor so that the counts survive a restart of the supervisor, and
  a session that brought it down is still refused when the resumer starts
  it.

  Restart intensities, chosen rather than left at their defaults:

    * A session has its own budget of 3 crashes in 60 seconds
      (`Joseph.Sessions.CrashBudget`). On the third it is marked `failed`
      and not started again, so one session can never use up the session
      supervisor's intensity on its own.
    * The session supervisor allows 20 restarts in 5 seconds. That is
      several sessions using up their budgets at the same moment, which
      means something they share is broken (the database, say). The
      supervisor then stops and this tree starts it again with every open
      session.
    * This tree allows 3 restarts in 5 seconds, the default. Beyond that
      it stops, and the application's supervisor decides; see
      `Joseph.Application`.
  """

  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Joseph.Sessions.Registry},
      {Task.Supervisor, name: Joseph.Sessions.TaskSupervisor},
      Joseph.Sessions.CrashBudget,
      {DynamicSupervisor,
       name: Joseph.Sessions.Supervisor, strategy: :one_for_one, max_restarts: 20, max_seconds: 5},
      Joseph.Sessions.Resumer
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 3, max_seconds: 5)
  end
end
