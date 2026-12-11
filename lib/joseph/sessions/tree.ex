defmodule Joseph.Sessions.Tree do
  @moduledoc """
  The supervision tree of the session processes.

  Its children, in the order they start:

    1. `Joseph.Sessions.Registry`, where each session's process is found
       by its ID.
    2. `Joseph.Sessions.TaskSupervisor`, for the work `Joseph.Sessions.CrashBudget`
       does outside its own process.
    3. `Joseph.Sessions.CrashBudget`, which restarts the session
       processes that crash and stops a session that keeps crashing.
    4. `Joseph.Sessions.Supervisor`, the `DynamicSupervisor` of the
       session processes. Every session is started through the crash
       budget (`Joseph.Sessions.CrashBudget.session_spec/1`), as a
       `:temporary` child, so this supervisor never restarts one itself.
    5. `Joseph.Sessions.Resumer`, which starts the processes of the
       sessions that are open.

  The strategy is `:rest_for_one`: when a child stops, every child after
  it is started again too. So whenever the session supervisor is started
  again, the resumer is as well, and the open sessions come back without
  anything having to call them. The crash budget keeps its counts in an
  ETS table that this supervisor's own process owns (made in `init/1`),
  so they outlive a restart of the crash budget as well as of the session
  supervisor, and a session that is being given up is still refused when
  the resumer starts it.

  Restart intensities:

    * A session has its own budget of 3 crashes in 60 seconds, with a
      pause before each restart (`Joseph.Sessions.CrashBudget`). On the
      third it is marked `failed` and not started again.
    * The session supervisor restarts nothing, since its children are
      `:temporary`, so its intensity never comes into play and it keeps
      the default.
    * This tree keeps the default of 3 restarts in 5 seconds. Its
      children are the registry, the task supervisor, the crash budget and
      the session supervisor, none of which should ever stop; one that
      stops 4 times in 5 seconds means something is wrong beyond a
      restart, and the tree stops for `Joseph.Application` to decide.
  """

  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Joseph.Sessions.CrashBudget.create_table()

    children = [
      {Registry, keys: :unique, name: Joseph.Sessions.Registry},
      {Task.Supervisor, name: Joseph.Sessions.TaskSupervisor},
      Joseph.Sessions.CrashBudget,
      {DynamicSupervisor, name: Joseph.Sessions.Supervisor, strategy: :one_for_one},
      Joseph.Sessions.Resumer
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
