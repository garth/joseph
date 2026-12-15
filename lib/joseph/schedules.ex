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
  Subscribes the caller to `:schedule_runs_changed`, sent whenever the
  scheduler writes a schedule's next firing: when it plans a schedule
  that is new or changed, and after each firing.
  """
  def subscribe_runs, do: Phoenix.PubSub.subscribe(Joseph.PubSub, "schedules:runs")

  @doc false
  def broadcast_runs_changed,
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, "schedules:runs", :schedule_runs_changed)

  @doc """
  Writes the schedule `id` as `text`, the whole of its file, replacing any
  there was. The text is checked first, and nothing is written unless it
  is a schedule. Returns `{:ok, schedule}`, `{:error, {:invalid_schedule,
  problems}}` or `{:error, {:file, path, reason}}`.
  """
  def write(id, text) when is_binary(id) and is_binary(text) do
    with {:ok, schedule} <- parse(id, text),
         :ok <- allowed(schedule),
         do: put(schedule, text)
  end

  # A change to a schedule can take away a run's right to feed a widget
  # (`Joseph.Widgets.Requests.feeder/1`), so it is made under the widgets'
  # lock: once it is read, no feeder write that missed it is in flight.
  defp put(schedule, text) do
    Joseph.Widgets.exclusive(fn ->
      with {:ok, _path} <- Vault.write(:schedules, schedule.id <> ".md", text) do
        Store.reload()
        {:ok, schedule}
      end
    end)
  end

  @doc """
  What stops the schedule's tasks from starting, as the repositories' git
  modes and the harnesses stand now, in the words `start_task` uses: a
  lane that the repository's mode does not allow, a branch in a
  repository whose mode is `direct`, or a model or effort that the
  schedule's harness (or the policy's default harness) does not take.
  `nil` when nothing does, and for a repository that is not listed, which
  a firing reports.

  `write/2` refuses a schedule that has one. A file can still come to have
  one, written by hand or because the repository's mode or the harnesses
  were changed later. Such a schedule stays in use, each firing fails and is reported,
  and the schedules overlay and `list_schedules` show this text.
  """
  def problem(%Schedule{} = schedule), do: lane_problem(schedule) || settings_problem(schedule)

  defp lane_problem(%Schedule{workspace: %{type: "repo"} = spec}) do
    case Joseph.Workspaces.check_lane(spec) do
      {:ok, _lane} -> nil
      {:error, {:unknown_repo, _repo}} -> nil
      {:error, reason} -> Joseph.Workspaces.explain(reason)
    end
  end

  defp lane_problem(%Schedule{}), do: nil

  # The same check `Joseph.Tasks.delegate/2` makes before it starts a
  # task, so a schedule that passes here can start one.
  defp settings_problem(%Schedule{model: nil, effort: nil}), do: nil

  defp settings_problem(%Schedule{} = schedule) do
    harness = schedule.harness || default_harness()
    model = Joseph.Harness.setting(schedule.model)
    effort = Joseph.Harness.setting(schedule.effort)

    case Joseph.Harness.check(harness, model, effort) do
      :ok ->
        nil

      {:error, {:unknown_harness, name}} ->
        "no harness called #{name} is configured. The harnesses are: " <>
          Enum.join(Joseph.Harness.names(), ", ")

      {:error, reason} ->
        reason |> Joseph.Harness.refusal() |> String.trim_trailing(".")
    end
  end

  @doc "The harness a schedule that names none starts its tasks in, as the policy has it now."
  def default_harness do
    case Joseph.Preferences.policy() do
      {:ok, policy} -> policy.default_harness
      {:error, _reason} -> %Joseph.Policy{}.default_harness
    end
  end

  defp allowed(schedule) do
    case problem(schedule) do
      nil -> :ok
      problem -> {:error, {:invalid_schedule, [problem]}}
    end
  end

  @doc """
  Removes the schedule `id`, its file and what the scheduler knew of it
  (`Joseph.Schedules.State`), so that a schedule made again under the
  same id inherits none of it, its latest run least of all. Returns `:ok`,
  `{:error, :not_found}` or `{:error, {:file, path, reason}}`.
  """
  def delete(id) when is_binary(id) do
    with true <- Schedule.valid_id?(id),
         {:ok, path} <- Vault.resolve(:schedules, id <> ".md") do
      result =
        Joseph.Widgets.exclusive(fn ->
          result = Vault.locked(:schedules, fn -> File.rm(path) end)
          Store.reload()
          if result in [:ok, {:error, :enoent}], do: Joseph.Repo.delete_all(state_query(id))
          result
        end)

      case result do
        :ok -> :ok
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, {:file, path, reason}}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  defp state_query(id) do
    import Ecto.Query, only: [from: 2]
    from s in Joseph.Schedules.State, where: s.id == ^id
  end

  @doc """
  Changes one setting of the schedule `id` in its file and leaves the rest
  of the file as it is: `"tz"` to a zone's name, `"paused"` to `true` or
  `false`, or `"lane"` to `"branch"`, `"direct"` or `nil`, which leaves
  the lane to the repository's git mode. Returns what `write/2` does, or
  `{:error, :not_found}`.

  Changing `tz` moves the schedule: the same times on the clock, in the
  new zone. Changing `"lane"` writes the file's `workspace` again on one
  line, and is refused for a schedule whose workspace is not a repository
  and for a lane the repository's mode does not allow.
  """
  def set(id, key, value) when key in ~w(tz paused) do
    # The lane is not checked here: a schedule whose lane the repository's
    # mode has since closed can still be paused, which the scheduler does
    # after three failures.
    with {:ok, _schedule, text} <- read(id),
         text = put_key(text, key, value),
         {:ok, schedule} <- parse(id, text),
         do: put(schedule, text)
  end

  def set(id, "lane", lane) when lane in [nil, "branch", "direct"] do
    with {:ok, schedule, text} <- read(id) do
      case schedule.workspace do
        %{type: "repo"} = spec ->
          spec = Map.put(spec, :lane, lane)
          pairs = for key <- [:type, :repo, :branch, :lane], spec[key], do: {key, spec[key]}
          write(id, put_key(text, "workspace", Jason.encode!(Jason.OrderedObject.new(pairs))))

        _other ->
          {:error,
           {:invalid_schedule, ["only a schedule whose workspace is a repository has a lane"]}}
      end
    end
  end

  defp read(id) do
    with %Schedule{} = schedule <- get(id),
         {:ok, path} <- Vault.resolve(:schedules, id <> ".md"),
         {:ok, text} <- File.read(path) do
      {:ok, schedule, text}
    else
      _ -> {:error, :not_found}
    end
  end

  # Replaces the key in the front matter, or adds a line at its end. The
  # key's value may run over indented lines below it, which go with it.
  defp put_key(text, key, value) do
    line = "#{key}: #{value}"

    case Regex.run(~r/\A(---[ \t]*\r?\n)(.*?)(\r?\n---[ \t]*(?:\r?\n.*)?)\z/s, text) do
      [_, open, yaml, rest] ->
        lines = String.split(yaml, "\n")
        mine? = &Regex.match?(~r/\A#{key}[ \t]*:/, &1)

        lines =
          case Enum.split_while(lines, &(not mine?.(&1))) do
            {_all, []} ->
              lines ++ [line]

            {before, [_old | later]} ->
              later = Enum.drop_while(later, &Regex.match?(~r/\A[ \t]+\S/, &1))
              before ++ [line] ++ Enum.reject(later, mine?)
          end

        open <> Enum.join(lines, "\n") <> rest

      nil ->
        text
    end
  end

  @doc """
  The schedules with what the scheduler knows of each: a list of
  `%{schedule: schedule, next_run_at: instant or nil, last_run_at:
  instant or nil, last_outcome: text or nil, problem: text or nil}`,
  ordered by ID. The instants are UTC, and `problem` is what `problem/1`
  says.
  """
  def overview(now \\ DateTime.utc_now()) do
    states = Joseph.Schedules.State |> Joseph.Repo.all() |> Map.new(&{&1.id, &1})

    for schedule <- list() do
      state = states[schedule.id]

      %{
        schedule: schedule,
        next_run_at: Joseph.Schedules.Scheduler.next_run(schedule, state, now),
        last_run_at: state && state.last_run_at,
        last_outcome: state && state.last_outcome,
        problem: problem(schedule)
      }
    end
  end

  @doc """
  The firing that comes first after `now`: `%{schedule: schedule,
  next_run_at: instant}`, or `nil` when no schedule will fire. Paused
  schedules are left out. Two at the same instant go by ID.
  """
  def next(now \\ DateTime.utc_now()) do
    now
    |> overview()
    |> Enum.filter(&(&1.next_run_at != nil and not &1.schedule.paused))
    |> Enum.min_by(&{DateTime.to_unix(&1.next_run_at, :microsecond), &1.schedule.id}, fn ->
      nil
    end)
    |> case do
      nil -> nil
      entry -> Map.take(entry, [:schedule, :next_run_at])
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
