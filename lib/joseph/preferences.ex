defmodule Joseph.Preferences do
  @moduledoc """
  The harness, model and effort the user chose in the web app, for
  Joseph and for tasks.

  They are kept in the database, one row for each, under the name of the
  policy key they stand in for. The harness is `coordinator.harness` or
  `delegation.default_harness`. A model and an effort belong to a harness,
  so their keys end in its name: `coordinator.model:codex`,
  `delegation.default_effort:claude-code`. So each harness keeps its own
  defaults, and changing the harness does not lose what was chosen for
  another one.

  A value chosen here comes before the one in AGENTS.md. With nothing
  chosen, the one in AGENTS.md applies, and with nothing there either the
  harness chooses. So for a task the order is: what `start_task` names,
  then what was chosen here, then AGENTS.md, then the harness. The model
  and effort in AGENTS.md belong to the harness AGENTS.md names, so they
  never apply to another one.

  Each choice is checked against what its harness takes before it is
  saved. If the harness's options change afterwards and it no longer takes
  a saved value, or a saved harness is no longer configured, the value is
  passed over as if it had not been chosen, so a stale choice cannot stop
  tasks from starting.

  `policy/0` is `Joseph.Policy.load/0` with these choices put in, and is
  what launches a session. Its `harness_defaults` hold the model and
  effort chosen for tasks in each harness, which is what a task started
  in a harness other than the default one gets.

  It also holds how much the user hears about the progress of tasks
  (`progress/0`, under the key `progress`): `off`, `important` (the
  default) or `all`. It is read each time a note is written or a task is
  checked, so a change takes effect without a restart. A task started
  with its own `progress` keeps that instead (`progress/1`).
  """

  alias Joseph.Harness
  alias Joseph.Policy
  alias Joseph.Preferences.Preference
  alias Joseph.Repo

  @scopes %{
    coordinator: %{
      harness: {:coordinator_harness, "coordinator.harness"},
      model: {:coordinator_model, "coordinator.model"},
      effort: {:coordinator_effort, "coordinator.effort"}
    },
    tasks: %{
      harness: {:default_harness, "delegation.default_harness"},
      model: {:default_model, "delegation.default_model"},
      effort: {:default_effort, "delegation.default_effort"}
    }
  }

  @type scope :: :coordinator | :tasks

  @doc "The policy with the user's choices put in, or the error `Joseph.Policy.load/0` gave."
  def policy do
    with {:ok, policy} <- Policy.load(), do: {:ok, apply_to(policy)}
  end

  @doc "Puts the user's choices into `policy`, each one only if its harness takes it."
  def apply_to(%Policy{} = policy) do
    stored = stored()

    policy =
      for scope <- Map.keys(@scopes), reduce: policy do
        policy -> apply_scope(policy, scope, stored)
      end

    defaults =
      for harness <- Harness.names(),
          chosen = chosen(stored, :tasks, harness),
          chosen != %{model: nil, effort: nil},
          into: %{},
          do: {harness, chosen}

    %{policy | harness_defaults: defaults}
  end

  defp apply_scope(policy, scope, stored) do
    {harness_field, _key} = @scopes[scope].harness
    configured = Map.fetch!(policy, harness_field)
    harness = harness_of(stored, scope, configured)
    chosen = chosen(stored, scope, harness)

    for what <- [:model, :effort], reduce: Map.put(policy, harness_field, harness) do
      policy ->
        {field, _key} = @scopes[scope][what]

        cond do
          chosen[what] != nil -> Map.put(policy, field, chosen[what])
          # What AGENTS.md says belongs to the harness it names.
          harness != configured -> Map.put(policy, field, nil)
          true -> policy
        end
    end
  end

  # The harness chosen for `scope`, if it is still configured, or else the
  # one AGENTS.md names.
  defp harness_of(stored, scope, configured) do
    case stored[key(scope, :harness)] do
      harness when is_binary(harness) ->
        if Harness.fetch(harness) == :error, do: configured, else: harness

      _ ->
        configured
    end
  end

  # The model and effort chosen for `scope` in `harness`, each only if the
  # harness still takes it.
  defp chosen(stored, scope, harness) do
    for what <- [:model, :effort], into: %{} do
      value = stored[key(scope, what, harness)]
      {what, if(value != nil and takes?(harness, what, value), do: value)}
    end
  end

  @doc """
  What the user chose for `scope` in the harness that applies to it: a map
  with `:model` and `:effort`, each a string or `nil`.
  """
  def get(scope) when is_map_key(@scopes, scope) do
    stored = stored()

    policy =
      case Policy.load() do
        {:ok, policy} -> policy
        _ -> %Policy{}
      end

    get(
      scope,
      harness_of(stored, scope, Map.fetch!(policy, field(scope)) || policy.default_harness)
    )
  end

  @doc "What the user chose for `scope` in `harness`, saved whether or not it still takes it."
  def get(scope, harness) when is_map_key(@scopes, scope) and is_binary(harness) do
    stored = stored()
    %{model: stored[key(scope, :model, harness)], effort: stored[key(scope, :effort, harness)]}
  end

  @doc """
  Everything the settings page shows for `scope`:

    * `:harness` is the harness that applies, `:configured_harness` the
      one AGENTS.md names, `:chosen_harness` the one chosen here (or
      `nil`), and `:harnesses` the names of every harness there is
    * `:options`, `:chosen`, `:configured` and `:ignored` are about the
      harness that applies: what it takes (see `t:Joseph.Harness.options/0`),
      what the user chose for it, what AGENTS.md says (only for the harness
      AGENTS.md names), and `:model` or `:effort` when the chosen one is
      no longer taken and is passed over
    * `:by_harness` holds `:options`, `:chosen`, `:configured` and
      `:ignored` for each harness, by name

  Returns `{:ok, map}`, or the error from a policy that cannot be read.
  """
  def describe(scope) when is_map_key(@scopes, scope) do
    with {:ok, policy} <- Policy.load() do
      stored = stored()
      configured_harness = Map.fetch!(policy, field(scope))
      harness = harness_of(stored, scope, configured_harness)

      by_harness =
        for name <- Enum.uniq(Harness.names() ++ [harness]), into: %{} do
          {name, about(policy, scope, name, configured_harness, stored)}
        end

      {:ok,
       by_harness[harness]
       |> Map.merge(%{
         harness: harness,
         configured_harness: configured_harness,
         chosen_harness: stored[key(scope, :harness)],
         harnesses: Harness.names(),
         by_harness: by_harness
       })}
    end
  end

  defp about(policy, scope, harness, configured_harness, stored) do
    chosen = %{
      model: stored[key(scope, :model, harness)],
      effort: stored[key(scope, :effort, harness)]
    }

    options =
      case Harness.options(harness) do
        {:ok, options} -> options
        :error -> %{models: [], efforts: []}
      end

    configured =
      if harness == configured_harness,
        do: %{
          model: Map.fetch!(policy, elem(@scopes[scope].model, 0)),
          effort: Map.fetch!(policy, elem(@scopes[scope].effort, 0))
        },
        else: %{model: nil, effort: nil}

    %{
      options: options,
      chosen: chosen,
      configured: configured,
      ignored:
        for(
          what <- [:model, :effort],
          chosen[what] != nil and not takes?(harness, what, chosen[what]),
          do: what
        )
    }
  end

  @doc """
  Saves the user's choice for `scope`. `attrs` has `:model` and `:effort`,
  and may have `:harness`. The model and effort are saved for that harness,
  or for the one that applies to `scope` when it has none. When `attrs`
  has the key `:harness`, the harness is saved too, and `nil` goes back
  to the one AGENTS.md names. `nil`, an empty string and `"default"`
  clear a choice.

  Returns `{:ok, chosen}`, `{:error, {:unknown_harness, name}}`,
  `{:error, {:unsupported, ...}}` as `Joseph.Harness.check/3` gives it when
  the harness does not take a value, in which case nothing is saved, or
  the error from a policy that cannot be read.
  """
  def put(scope, attrs) when is_map_key(@scopes, scope) do
    model = Harness.setting(attrs[:model])
    effort = Harness.setting(attrs[:effort])
    chosen_harness = if Map.has_key?(attrs, :harness), do: Harness.setting(attrs[:harness])

    with {:ok, policy} <- Policy.load(),
         configured = Map.fetch!(policy, field(scope)),
         harness = harness_for(attrs, chosen_harness, scope, configured),
         :ok <- Harness.check(harness, model, effort),
         {:ok, _} <-
           Repo.transaction(fn ->
             if Map.has_key?(attrs, :harness), do: store(key(scope, :harness), chosen_harness)
             store(key(scope, :model, harness), model)
             store(key(scope, :effort, harness), effort)
           end) do
      {:ok, %{model: model, effort: effort}}
    end
  end

  @doc """
  Goes back to the defaults for `scope`: forgets the harness chosen for it
  and the model and effort chosen for it in `harness`. Returns
  `{:ok, %{model: nil, effort: nil}}`.
  """
  def clear(scope, harness) when is_map_key(@scopes, scope) and is_binary(harness) do
    {:ok, _} =
      Repo.transaction(fn ->
        store(key(scope, :harness), nil)
        store(key(scope, :model, harness), nil)
        store(key(scope, :effort, harness), nil)
      end)

    {:ok, %{model: nil, effort: nil}}
  end

  @progress_levels Joseph.Sessions.Session.progress_levels()
  @default_progress "important"

  @doc """
  How much the user hears about the progress of tasks, as chosen in the
  web app: `"off"`, `"important"` or `"all"`. `"important"` when nothing
  has been chosen.
  """
  def progress do
    case Repo.get(Preference, "progress") do
      %Preference{value: value} when value in @progress_levels -> value
      _ -> @default_progress
    end
  end

  @doc """
  The progress level that applies to `session`: its own, given when it was
  started, or else the user's choice (`progress/0`).
  """
  def progress(%{progress: level}) when level in @progress_levels, do: level
  def progress(_session), do: progress()

  @doc """
  Saves how much the user hears about progress. `nil`, an empty string and
  `"default"` go back to the default, `"important"`. Returns `{:ok, level}`
  or `{:error, :invalid}`.
  """
  def put_progress(level) when level in [nil, "", "default"] do
    store("progress", nil)
    {:ok, @default_progress}
  end

  def put_progress(level) when level in @progress_levels do
    store("progress", level)
    {:ok, level}
  end

  def put_progress(_level), do: {:error, :invalid}

  @doc "The voice chosen to read replies aloud, or `nil`. See `Joseph.Speech.voice/0`."
  def speech_voice do
    with %Preference{value: value} <- Repo.get(Preference, "speech.voice"), do: value
  end

  @doc "Saves the voice that reads replies aloud, or forgets it with `nil`."
  def put_speech_voice(name) when is_binary(name) or is_nil(name) do
    store("speech.voice", name)
    :ok
  end

  @max_archive_days 365

  @doc """
  How many days an archived task's files are kept before they are removed
  (`Joseph.Sessions.Cleanup`): its scratch area or worktree, or the
  directory a task with no workspace started in. `0` removes them when the
  task is archived. When nothing has been chosen it is
  `config :joseph, :archive, keep_days:`, which is 7 unless set.
  """
  def archive_days do
    with %Preference{value: value} <- Repo.get(Preference, "archive.keep_days"),
         {days, ""} <- Integer.parse(value),
         true <- days in 0..@max_archive_days do
      days
    else
      _ -> default_archive_days()
    end
  end

  @doc "The number of days `archive_days/0` gives when the user has chosen none."
  def default_archive_days,
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(:keep_days, 7)

  @doc "The most days `put_archive_days/1` takes."
  def max_archive_days, do: @max_archive_days

  @doc """
  Saves how many days an archived task's files are kept: a whole number
  from 0 to #{@max_archive_days}, as an integer or a string. `nil` and an
  empty string go back to the default (`default_archive_days/0`). Returns
  `{:ok, days}` or `{:error, :invalid}`.
  """
  def put_archive_days(days) when days in [nil, ""] do
    store("archive.keep_days", nil)
    {:ok, default_archive_days()}
  end

  def put_archive_days(days) when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {days, ""} -> put_archive_days(days)
      _ -> {:error, :invalid}
    end
  end

  def put_archive_days(days) when is_integer(days) and days in 0..@max_archive_days do
    store("archive.keep_days", Integer.to_string(days))
    {:ok, days}
  end

  def put_archive_days(_days), do: {:error, :invalid}

  @doc """
  After how many days a task that completed or was cancelled is archived
  by the server itself (`Joseph.Sessions.AutoArchive`), counted from its
  end or from the last time it was unarchived. `0` leaves every task
  until somebody archives it. When nothing has been chosen it is
  `config :joseph, :archive, after_days:`, which is 14 unless set.
  """
  def archive_after_days do
    with %Preference{value: value} <- Repo.get(Preference, "archive.after_days"),
         {days, ""} <- Integer.parse(value),
         true <- days in 0..@max_archive_days do
      days
    else
      _ -> default_archive_after_days()
    end
  end

  @doc "The number of days `archive_after_days/0` gives when the user has chosen none."
  def default_archive_after_days,
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(:after_days, 14)

  @doc """
  Saves after how many days a finished task is archived by itself: a
  whole number from 0 to #{@max_archive_days}, as an integer or a string,
  where 0 is never. `nil` and an empty string go back to the default
  (`default_archive_after_days/0`). Returns `{:ok, days}` or
  `{:error, :invalid}`.
  """
  def put_archive_after_days(days) when days in [nil, ""] do
    store("archive.after_days", nil)
    {:ok, default_archive_after_days()}
  end

  def put_archive_after_days(days) when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {days, ""} -> put_archive_after_days(days)
      _ -> {:error, :invalid}
    end
  end

  def put_archive_after_days(days) when is_integer(days) and days in 0..@max_archive_days do
    store("archive.after_days", Integer.to_string(days))
    {:ok, days}
  end

  def put_archive_after_days(_days), do: {:error, :invalid}

  # The harness a choice is saved for: the one it names, the one AGENTS.md
  # names when it names none on purpose, and otherwise the one in use.
  defp harness_for(attrs, chosen_harness, scope, configured) do
    cond do
      chosen_harness -> chosen_harness
      Map.has_key?(attrs, :harness) -> configured
      true -> harness_of(stored(), scope, configured)
    end
  end

  @connectors "policy.connectors"

  @no_connectors "it named connectors before and now says nothing of them, so nobody knows " <>
                   "which tools have to ask. Put the list back, or write connectors: [] to " <>
                   "have none"

  @doc """
  The policy's connectors for the launch of a task's agent:
  `{:ok, connectors}`, or the error `Joseph.Policy.load/0` gave.

  Once a policy has named connectors, that is kept under the key
  `policy.connectors`, and only a policy that says `connectors: []` takes
  it back. Until then a policy that cannot be read, or that says nothing of
  connectors (the file is gone or empty, its front matter is broken, or the
  key was left out), is an error: nobody then knows which tools have to
  ask, so nothing may be launched. On a server that has never had
  connectors it is `{:ok, []}`, and a slip in the file does not keep a task
  from being resumed.
  """
  def connectors do
    case Policy.load() do
      {:ok, %Policy{connectors: [_ | _] = connectors}} ->
        if not connectors?(), do: store(@connectors, "true")
        {:ok, connectors}

      {:ok, %Policy{connectors_given?: true}} ->
        store(@connectors, nil)
        {:ok, []}

      {:ok, %Policy{}} ->
        if connectors?(), do: {:error, {:invalid_policy, [@no_connectors]}}, else: {:ok, []}

      {:error, _reason} = error ->
        if connectors?(), do: error, else: {:ok, []}
    end
  end

  defp connectors?, do: Repo.get(Preference, @connectors) != nil

  defp key(scope, what), do: elem(@scopes[scope][what], 1)
  defp key(scope, what, harness), do: "#{key(scope, what)}:#{harness}"

  defp field(scope), do: elem(@scopes[scope].harness, 0)

  defp stored, do: Preference |> Repo.all() |> Map.new(&{&1.key, &1.value})

  defp store(key, nil) do
    case Repo.get(Preference, key) do
      nil -> :ok
      preference -> Repo.delete!(preference)
    end
  end

  defp store(key, value) do
    Repo.insert!(%Preference{key: key, value: value},
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: :key
    )
  end

  defp takes?(harness, :model, value), do: Harness.check(harness, value, nil) == :ok
  defp takes?(harness, :effort, value), do: Harness.check(harness, nil, value) == :ok
end
