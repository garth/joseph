defmodule Joseph.Schedules do
  @moduledoc """
  The schedules: files in the vault's `schedules/` folder, one per
  schedule, named `<id>.md` (see `Joseph.Schedules.Schedule` for what a
  file says).

  They are in the vault so that they can be changed while the server runs
  and come back with the vault when a server is restored. Nothing about a
  schedule is set in the service's configuration. A file may be written by
  hand, by a sync tool or through `write/2`, and `Joseph.Schedules.Store`
  notices within its poll interval (`config :joseph, :schedules,
  poll_interval: milliseconds`, five seconds unless set).

  This is the storage only. Nothing fires a schedule yet.
  """

  alias Joseph.Schedules.Schedule
  alias Joseph.Schedules.Store
  alias Joseph.Vault

  @doc "The schedules in use, ordered by ID."
  defdelegate list, to: Store

  @doc "The schedule `id`, or `nil`."
  def get(id), do: Store.get(id)

  @doc """
  The files in the folder that are not schedules as they stand: a map of
  file name to the list of problems with it.
  """
  defdelegate problems, to: Store

  @doc "Reads the folder now, without waiting for the next poll."
  defdelegate reload, to: Store

  @doc """
  Subscribes the caller to `{:schedules_changed, changes}`, sent whenever
  a reading of the folder differs from the one before. `changes` has
  `:added`, `:changed` and `:removed`, each a list of IDs, and
  `:problems` as `problems/0` gives them.
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, "schedules")

  @doc """
  Writes the schedule `id` as `text`, the whole of its file, replacing any
  there was. The text is checked first, and nothing is written unless it
  is a schedule. Returns `{:ok, schedule}`, `{:error, {:invalid_schedule,
  problems}}` or `{:error, {:file, path, reason}}`.
  """
  def write(id, text) when is_binary(id) and is_binary(text) do
    with {:ok, schedule} <- parse(id, text),
         {:ok, _path} <- Vault.write(:schedules, id <> ".md", text) do
      Store.reload()
      {:ok, schedule}
    end
  end

  @doc """
  Removes the schedule `id` and its file. Returns `:ok`,
  `{:error, :not_found}` or `{:error, {:file, path, reason}}`.
  """
  def delete(id) when is_binary(id) do
    with true <- Schedule.valid_id?(id),
         {:ok, path} <- Vault.resolve(:schedules, id <> ".md") do
      result = Vault.locked(:schedules, fn -> File.rm(path) end)
      Store.reload()

      case result do
        :ok -> :ok
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, {:file, path, reason}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Checks `text` as the file of the schedule `id`, without writing anything."
  def parse(id, text) do
    with {:error, problems} <- Schedule.parse(id, text),
         do: {:error, {:invalid_schedule, problems}}
  end
end
