defmodule Joseph.Usage.Supervisor do
  @moduledoc """
  Codex's app server (when Codex is configured) and the collector that
  asks it. The two are independent, so one that stops is started again
  alone. The app server process starts no Codex until it is first asked,
  and stops Codex again when it has not been asked for a while.
  """

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    codex? = Keyword.get_lazy(opts, :codex, fn -> Joseph.Harness.fetch("codex") != :error end)
    app_server = if codex?, do: [Joseph.Usage.Codex.AppServer], else: []

    collector =
      {Joseph.Usage.Collector,
       Keyword.put(opts, :app_server, codex? && Joseph.Usage.Codex.AppServer)}

    Supervisor.init(app_server ++ [collector], strategy: :one_for_one)
  end
end
