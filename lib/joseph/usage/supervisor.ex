defmodule Joseph.Usage.Supervisor do
  @moduledoc """
  Codex's app server (when Codex is configured) and the collector that
  asks it and the other sources. GitHub Copilot's headless server is
  started for each request and needs no process here. The two are independent, so one that stops is started again
  alone. The app server process starts no Codex until it is first asked,
  and stops Codex again when it has not been asked for a while.
  """

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    codex? = Keyword.get_lazy(opts, :codex, fn -> Joseph.Harness.fetch("codex") != :error end)
    app_server = if codex?, do: [Joseph.Usage.Codex.AppServer], else: []

    copilot? =
      Keyword.get_lazy(opts, :copilot, fn -> Joseph.Harness.fetch("copilot") != :error end)

    collector =
      {Joseph.Usage.Collector,
       opts
       |> Keyword.put(:app_server, codex? && Joseph.Usage.Codex.AppServer)
       |> Keyword.put(:copilot, copilot?)}

    Supervisor.init(app_server ++ [collector], strategy: :one_for_one)
  end
end
