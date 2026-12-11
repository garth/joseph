defmodule Joseph.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      JosephWeb.Telemetry,
      Joseph.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:joseph, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:joseph, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Joseph.PubSub},
      JosephWeb.Presence,
      {Registry, keys: :unique, name: Joseph.Sessions.Registry},
      {DynamicSupervisor, name: Joseph.Sessions.Supervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: Joseph.Terminal.Registry},
      {DynamicSupervisor, name: Joseph.Terminal.Supervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: Joseph.Dictation.Registry},
      {Task.Supervisor, name: Joseph.Dictation.TaskSupervisor},
      Joseph.Dictation.GPU,
      Joseph.Auth.Throttle,
      Joseph.Tasks.Dispatcher,
      Joseph.Sessions.Boot,
      {Joseph.Schedules.Store, schedules()},
      {Joseph.MCP.Server, socket: Joseph.MCP.socket_path()}
    ]

    children =
      children ++ sweeper() ++ notifier() ++ scheduler() ++ usage() ++ [JosephWeb.Endpoint]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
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

  # Tests call the notifier's functions themselves.
  defp notifier do
    if Application.get_env(:joseph, :push_notifier, true) do
      [{Task.Supervisor, name: Joseph.Push.TaskSupervisor}, Joseph.Push.Notifier]
    else
      []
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

  # The usage sources are read this often. Tests read them when they
  # choose to.
  defp usage do
    config = Application.get_env(:joseph, :usage, [])

    case Keyword.get(config, :interval, :timer.minutes(1)) do
      nil ->
        []

      interval ->
        if Joseph.Usage.enabled?(),
          do: [{Joseph.Usage.Collector, Keyword.put(config, :interval, interval)}],
          else: []
    end
  end

  defp sweeper do
    case :joseph
         |> Application.get_env(:workspaces, [])
         |> Keyword.get(:sweep_interval, :timer.hours(1)) do
      nil -> []
      interval -> [{Joseph.Workspaces.Sweeper, interval}]
    end
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
