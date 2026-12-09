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

  `Joseph.Schedules.Scheduler` fires them, `Joseph.Schedules.Timing` says
  when, and `Joseph.Schedules.Zone` has the time zones.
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

  @doc """
  Changes one setting of the schedule `id` in its file and leaves the rest
  of the file as it is: `"tz"` to a zone's name, or `"paused"` to `true`
  or `false`. Returns what `write/2` does, or `{:error, :not_found}`.

  Changing `tz` moves the schedule: the same times on the clock, in the
  new zone.
  """
  def set(id, key, value) when key in ~w(tz paused) do
    with %Schedule{} <- get(id) || {:error, :not_found},
         {:ok, path} <- Vault.resolve(:schedules, id <> ".md"),
         {:ok, text} <- File.read(path) do
      write(id, put_key(text, key, value))
    else
      {:error, reason} when is_atom(reason) and reason != :not_found -> {:error, :not_found}
      error -> error
    end
  end

  # Replaces the key's line in the front matter, or adds one at its end.
  defp put_key(text, key, value) do
    line = "#{key}: #{value}"

    case Regex.run(~r/\A(---[ \t]*\r?\n)(.*?)(\r?\n---[ \t]*(?:\r?\n.*)?)\z/s, text) do
      [_, open, yaml, rest] ->
        lines = String.split(yaml, "\n")
        mine? = &Regex.match?(~r/\A#{key}[ \t]*:/, &1)

        lines =
          if Enum.any?(lines, mine?),
            do: Enum.map(lines, &if(mine?.(&1), do: line, else: &1)),
            else: lines ++ [line]

        open <> Enum.join(lines, "\n") <> rest

      nil ->
        text
    end
  end

  @doc """
  The schedules with what the scheduler knows of each: a list of
  `%{schedule: schedule, next_run_at: instant or nil, last_run_at:
  instant or nil, last_outcome: text or nil}`, ordered by ID. The
  instants are UTC.
  """
  def overview(now \\ DateTime.utc_now()) do
    states = Joseph.Schedules.State |> Joseph.Repo.all() |> Map.new(&{&1.id, &1})

    for schedule <- list() do
      state = states[schedule.id]

      %{
        schedule: schedule,
        next_run_at: Joseph.Schedules.Scheduler.next_run(schedule, state, now),
        last_run_at: state && state.last_run_at,
        last_outcome: state && state.last_outcome
      }
    end
  end

  @doc """
  The zone a schedule's times are in, or `nil` for one that names no time
  on the clock: an interval, or an instant given in UTC.
  """
  def zone(%Schedule{trigger: {:cron, _}, tz: zone}), do: zone
  def zone(%Schedule{trigger: {:at, %NaiveDateTime{}}, tz: zone}), do: zone
  def zone(%Schedule{}), do: nil

  @doc "An interval in seconds as a schedule file writes it: `6h`, `30m`, `90s`."
  def interval(seconds) when is_integer(seconds) do
    {unit, size} =
      Enum.find([{"d", 86_400}, {"h", 3600}, {"m", 60}, {"s", 1}], fn {_unit, size} ->
        rem(seconds, size) == 0
      end)

    "#{div(seconds, size)}#{unit}"
  end

  @doc "Checks `text` as the file of the schedule `id`, without writing anything."
  def parse(id, text) do
    with {:error, problems} <- Schedule.parse(id, text),
         do: {:error, {:invalid_schedule, problems}}
  end
end
