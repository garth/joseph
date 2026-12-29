defmodule Joseph.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # Before anything can crash with a token in its state.
    Joseph.CrashLog.install()

    # The configuration has read the server's secrets by now. Nothing the
    # server starts from here on is to inherit them (`Joseph.ServerEnv`).
    Joseph.ServerEnv.forget_secrets()
    warn_without_git_jail()

    # Before any session's process starts: a task that is started again
    # at boot needs the folder of its socket checked by then.
    Joseph.MCP.TasksSocket.ready(Joseph.MCP.socket_path())

    children = [
      # A tmux server left by an earlier run is not to go on keeping the
      # server's variables for the agents it starts. In a task of its
      # own, so that a tmux that does not answer cannot hold up the boot.
      {Task, &scrub_tmux/0},
      JosephWeb.Telemetry,
      Joseph.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:joseph, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:joseph, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Joseph.PubSub},
      # The helpers that open files the server reads but does not trust
      # (`Joseph.VerifiedFile`), so that no open waits in the runtime.
      Joseph.VerifiedFile.Opener,
      # The order in which writers take a vault folder, before anything
      # that writes to the vault.
      Joseph.Vault.Queue,
      JosephWeb.Presence,
      # The HTML of the messages rendered so far, before any page is drawn.
      JosephWeb.Markdown.Cache,
      # Restarts the editor when a device is logged out, and keeps it shut
      # until it has restarted.
      Joseph.Editor.Guard,
      # Masks the history as it is written, so it starts before any
      # session does. Off in tests, which sweep themselves.
      Joseph.History.Masker,
      {Registry, keys: :unique, name: Joseph.Terminal.Registry},
      {DynamicSupervisor, name: Joseph.Terminal.Supervisor, strategy: :one_for_one},
      # The Android apps that have their own connection open (Joseph.Phone).
      {Registry, keys: :duplicate, name: Joseph.Phone.Registry},
      # The nonces for showing that a phone was unlocked when its
      # assistant gesture sent a message.
      Joseph.Phone.Unlock,
      {Registry, keys: :unique, name: Joseph.Dictation.Registry},
      {Task.Supervisor, name: Joseph.Dictation.TaskSupervisor},
      # The notices to the senders of messages a closing task never read.
      {Task.Supervisor, name: Joseph.Messages.TaskSupervisor},
      # The quick guesses at the topics of the user's messages.
      Joseph.Dictation.GPU,
      # The quick lane's rate limit and its kept forecasts.
      Joseph.QuickAnswers.Limiter,
      # How much speech a device may ask for, and how much is made at once.
      Joseph.Speech.Limiter,
      Joseph.ServerStatus,
      # The workspaces' sizes on disk, measured on request for the
      # workspaces overlay.
      Joseph.Workspaces.Sizes,
      Joseph.Auth.Throttle,
      # The limit on how many pushes are sent at once, by anything.
      Joseph.Push.Slots,
      Joseph.Tasks.Dispatcher,
      # The session processes, with their registry, crash budget and
      # resumer. A restart among them leaves the other children alone;
      # see `Joseph.Sessions.Tree`.
      Joseph.Sessions.Tree,
      Joseph.Sessions.Boot,
      # Removes an archived session's files away from whoever archived it.
      {Task.Supervisor, name: Joseph.Sessions.CleanupSupervisor},
      # Looks for a new named workspace's favicon (Joseph.Workspaces.Icons).
      {Task.Supervisor, name: Joseph.Workspaces.IconSupervisor},
      {Joseph.Schedules.Store, schedules()},
      # The subscriptions' files (Joseph.Subscriptions), read by a store
      # of their own.
      Supervisor.child_spec({Joseph.Schedules.Store, Joseph.Subscriptions.store_options()},
        id: Joseph.Subscriptions.Store
      ),
      {Joseph.MCP.Server, socket: Joseph.MCP.socket_path()}
    ]

    children = children ++ timed() ++ [JosephWeb.Endpoint]

    # The children are independent of one another, so one that stops is
    # started again alone. Supervisor's default intensity, 3 restarts in
    # 5 seconds, is right here: more than that means the server cannot
    # run, and it stops, for systemd to start it again.
    opts = [strategy: :one_for_one, name: Joseph.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    JosephWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # tmux may be missing, or running and not answering. A failure is
  # tried again, later each time and then every hour, for as long as the
  # server runs: each agent's launcher removes the variables whatever tmux
  # holds, but a tmux that still hands them on is worth saying so about
  # until it stops.
  @scrub_retries [:timer.seconds(30), :timer.minutes(2), :timer.minutes(10)]
  @scrub_every :timer.hours(1)

  defp scrub_tmux(retries \\ @scrub_retries) do
    result =
      try do
        Joseph.Harness.Tmux.scrub()
      rescue
        error -> {:error, Exception.message(error)}
      end

    case result do
      {:ok, names} ->
        if names != [],
          do: Logger.info("Removed #{length(names)} of the server's variables from tmux")

        report_holders()

      {:error, reason} ->
        {wait, later, level} =
          case retries do
            [wait | later] -> {wait, later, :warning}
            [] -> {@scrub_every, [], :error}
          end

        Logger.log(
          level,
          "Could not clean tmux's environment (#{Joseph.Failure.name(reason)}); " <>
            "trying again in #{div(wait, 1000)} s"
        )

        Process.sleep(wait)
        scrub_tmux(later)
    end
  end

  # Without bubblewrap the server's git commands on local files run
  # outside a sandbox (`Joseph.Workspaces.Git.Call`), which is the default
  # outside the NixOS module.
  defp warn_without_git_jail do
    if Application.get_env(:joseph, :git_jail) in [nil, "", false] and
         Application.get_env(:joseph, :warn_without_git_jail, true) do
      Logger.warning(
        "JOSEPH_GIT_JAIL is not set, so the server's git commands on local files run " <>
          "without a sandbox"
      )
    end
  end

  # What a scrub cannot reach: tmux's own process, the agents started
  # before the server stopped handing its variables on, and what those
  # agents started, keep them until they exit. Said once at boot, by name
  # only, with how to end it.
  defp report_holders do
    case Joseph.Harness.Tmux.holders() do
      {:ok, holders, unread} ->
        if holders != [], do: Logger.error(holders_text(holders))

        if unread != [] do
          Logger.warning(
            "Could not read the environment of #{length(unread)} of tmux's processes, which may " <>
              "hold the server's variables: #{Enum.join(unread, ", ")}"
          )
        end

      {:error, reason} ->
        Logger.warning(
          "Could not check tmux's processes for the server's variables: #{Joseph.Failure.name(reason)}"
        )
    end
  rescue
    error ->
      Logger.warning(
        "Could not check tmux's processes: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )
  end

  @doc false
  # The error for `Joseph.Harness.Tmux.holders/1`'s answer.
  def holders_text(holders) do
    names = holders |> Enum.flat_map(& &1.names) |> Enum.uniq() |> Enum.sort()

    which =
      Enum.map_join(holders, ", ", fn
        %{kind: :tmux, pid: pid} -> "tmux's own process (#{pid})"
        %{kind: :agent, session: session, pid: pid} -> "#{session} (#{pid})"
        %{kind: :program, session: nil, pid: pid} -> "a program an agent left running (#{pid})"
        %{kind: :program, session: session, pid: pid} -> "a program of #{session} (#{pid})"
      end)

    "Processes started in tmux still hold the server's variables #{Enum.join(names, ", ")}: " <>
      "#{which}. They keep them until they exit. To end it, stop the service, " <>
      "run `tmux -L #{Joseph.Harness.Tmux.socket()} kill-server` as its user, end any program " <>
      "listed that is still running, and start the service again " <>
      "(the agents are stopped and resumed); see docs/upgrading.md"
  end

  # Tests call the notifier's functions themselves.
  defp notifier do
    if Application.get_env(:joseph, :push_notifier, true) do
      [{Task.Supervisor, name: Joseph.Push.TaskSupervisor}, {Joseph.Push.Notifier, replay: true}]
    else
      []
    end
  end

  # The broker's messages, handed to the subscriptions: only with a broker
  # to connect to. The connection asks the dispatcher for its filters, so
  # a restart of the dispatcher restarts the connection too. The courier
  # gives the browsers what the dispatcher sent, and the starter starts
  # the tasks of the messages it hands on.
  defp mqtt do
    case Joseph.Subscriptions.mqtt() do
      nil ->
        []

      mqtt ->
        children = [
          Joseph.Subscriptions.Courier,
          Joseph.Subscriptions.Starter,
          Joseph.Subscriptions.Dispatcher,
          {Joseph.Subscriptions.Connection,
           Keyword.take(mqtt, ~w(url username password_file client_id keep_alive)a)}
        ]

        [
          %{
            id: Joseph.Subscriptions.Supervisor,
            type: :supervisor,
            start:
              {Supervisor, :start_link,
               [children, [strategy: :rest_for_one, name: Joseph.Subscriptions.Supervisor]]}
          }
        ]
    end
  end

  # Devices that have gone unused for too long are revoked this often.
  # Tests do it themselves.
  defp device_expiry do
    case Application.get_env(:joseph, :device_expiry, :timer.hours(1)) do
      nil -> []
      every -> [{Joseph.Auth.Expiry, every}]
    end
  end

  # The scheduler looks for schedules that are due this often. Tests fire
  # them themselves.
  defp scheduler do
    case :joseph |> Application.get_env(:schedules, []) |> Keyword.get(:tick, 1_000) do
      nil -> []
      tick -> [{Joseph.Schedules.Scheduler, tick}]
    end
  end

  # The schedule files are read again this often. Tests read them when
  # they choose to.
  defp schedules do
    [
      poll_interval:
        :joseph
        |> Application.get_env(:schedules, [])
        |> Keyword.get(:poll_interval, :timer.seconds(5))
    ]
  end

  # Plan usage (Joseph.Usage) is read on a timer. Tests read it themselves.
  # Widgets are checked for stale data this often. Tests check them
  # themselves.
  defp widget_stale do
    case Application.get_env(:joseph, :widget_stale_check, 60_000) do
      nil -> []
      every -> [{Joseph.Widgets.Stale, every}]
    end
  end

  # The links between tasks are looked after this often
  # (Joseph.Messages.Watch). Tests run the checks themselves.
  defp messages_watch do
    case Application.get_env(:joseph, :messages_watch, 60_000) do
      nil -> []
      every -> [{Joseph.Messages.Watch, every}]
    end
  end

  # What is owed about tasks that have closed is done this often, if the
  # call that closed them could not. Tests do it themselves.
  defp endings_watch do
    case Application.get_env(:joseph, :endings_watch, 30_000) do
      nil -> []
      every -> [{Joseph.Tasks.Endings.Watch, every}]
    end
  end

  @doc """
  The children that a setting switches on, most of them to do something
  every so often. The tests switch most of them off, and one of them
  checks here that a child is started when its setting is there.
  """
  def timed do
    sweeper() ++
      icon_backfill() ++
      notifier() ++
      device_expiry() ++
      scheduler() ++
      usage() ++
      widget_stale() ++
      messages_watch() ++
      endings_watch() ++
      [Joseph.Needs.Watch] ++
      limit_resets() ++
      topic_settle() ++
      topic_backfill() ++
      mqtt()
  end

  # Tasks stopped by a usage limit are started again after its reset
  # (Joseph.Tasks.Resets). Tests make the passes themselves.
  defp limit_resets do
    if Joseph.Tasks.Resets.setting(:tick), do: [Joseph.Tasks.Resets], else: []
  end

  # Messages nothing has filed under a topic are given the default one
  # this often. Tests settle them themselves.
  defp topic_settle do
    case Application.get_env(:joseph, :topic_settle_check, 30_000) do
      nil -> []
      every -> [{Joseph.Topics.Settle, every}]
    end
  end

  # The conversation in use is sorted into topics when there is enough to
  # sort and Joseph is idle (`Joseph.Topics.Backfill`). Tests run it
  # themselves.
  defp topic_backfill do
    case Joseph.Topics.Backfill.setting(:check) do
      nil -> []
      every -> [{Joseph.Topics.AutoBackfill, every}]
    end
  end

  defp usage do
    config = Application.get_env(:joseph, :usage, [])

    if Joseph.Usage.enabled?() and Keyword.get(config, :interval, :timer.minutes(1)),
      do: [{Joseph.Usage.Supervisor, config}],
      else: []
  end

  defp sweeper do
    case :joseph
         |> Application.get_env(:workspaces, [])
         |> Keyword.get(:sweep_interval, :timer.hours(1)) do
      nil -> []
      interval -> [{Joseph.Workspaces.Sweeper, interval}]
    end
  end

  defp icon_backfill do
    case Joseph.Workspaces.Icons.setting(:backfill, :timer.hours(1)) do
      nil -> []
      every -> [{Joseph.Workspaces.IconBackfill, every}]
    end
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
