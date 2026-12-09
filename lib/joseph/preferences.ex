defmodule Joseph.Preferences do
  @moduledoc """
  The model and effort the user chose in the web app, for Joseph
  and for tasks.

  They are kept in the database, one row for each, under the name of the
  policy key they stand in for: `coordinator.model`, `coordinator.effort`,
  `delegation.default_model` and `delegation.default_effort`. A value
  chosen here comes before the one in AGENTS.md. With nothing chosen, the
  one in AGENTS.md applies, and with nothing there either the harness
  chooses. So for a task the order is: what `start_task` names, then what
  was chosen here, then AGENTS.md, then the harness.

  The harness is not chosen here. It stays with AGENTS.md
  (`coordinator.harness` and `delegation.default_harness`), and a choice
  is checked against what that harness takes before it is saved. If the
  harness is changed afterwards and no longer takes a saved value, the
  value is passed over as if it had not been chosen, so a stale choice
  cannot stop tasks from starting.

  `policy/0` is `Joseph.Policy.load/0` with these choices put in, and is
  what launches a session.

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
      harness: :coordinator_harness,
      model: {:coordinator_model, "coordinator.model"},
      effort: {:coordinator_effort, "coordinator.effort"}
    },
    tasks: %{
      harness: :default_harness,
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

    for {scope, _fields} <- @scopes, what <- [:model, :effort], reduce: policy do
      policy ->
        {field, key} = @scopes[scope][what]
        value = stored[key]

        if value != nil and takes?(Map.fetch!(policy, @scopes[scope].harness), what, value),
          do: Map.put(policy, field, value),
          else: policy
    end
  end

  @doc "What the user chose for `scope`: a map with `:model` and `:effort`, each a string or `nil`."
  def get(scope) when is_map_key(@scopes, scope) do
    stored = stored()
    %{model: stored[key(scope, :model)], effort: stored[key(scope, :effort)]}
  end

  @doc """
  Everything the settings page shows for `scope`:

    * `:harness` is the harness the choice is for, and `:options` what it
      takes (see `t:Joseph.Harness.options/0`)
    * `:chosen` is what the user chose
    * `:configured` is what AGENTS.md says, which applies where nothing
      is chosen
    * `:ignored` lists `:model` or `:effort` when the chosen one is no
      longer taken by the harness and is passed over

  Returns `{:ok, map}`, or the error from a policy that cannot be read.
  """
  def describe(scope) when is_map_key(@scopes, scope) do
    with {:ok, policy} <- Policy.load() do
      fields = @scopes[scope]
      harness = Map.fetch!(policy, fields.harness)
      chosen = get(scope)

      options =
        case Harness.options(harness) do
          {:ok, options} -> options
          :error -> %{models: [], efforts: []}
        end

      {:ok,
       %{
         harness: harness,
         options: options,
         chosen: chosen,
         configured: %{
           model: Map.fetch!(policy, elem(fields.model, 0)),
           effort: Map.fetch!(policy, elem(fields.effort, 0))
         },
         ignored:
           for(
             what <- [:model, :effort],
             chosen[what] != nil and not takes?(harness, what, chosen[what]),
             do: what
           )
       }}
    end
  end

  @doc """
  Saves the user's choice for `scope`. `attrs` has `:model` and `:effort`.
  `nil`, an empty string and `"default"` clear a choice.

  Returns `{:ok, chosen}`, `{:error, {:unsupported, ...}}` as
  `Joseph.Harness.check/3` gives it when the harness does not take a
  value, in which case nothing is saved, or the error from a policy that
  cannot be read.
  """
  def put(scope, attrs) when is_map_key(@scopes, scope) do
    model = Harness.setting(attrs[:model])
    effort = Harness.setting(attrs[:effort])

    with {:ok, policy} <- Policy.load(),
         harness = Map.fetch!(policy, @scopes[scope].harness),
         :ok <- Harness.check(harness, model, effort),
         {:ok, _} <-
           Repo.transaction(fn ->
             store(key(scope, :model), model)
             store(key(scope, :effort), effort)
           end) do
      {:ok, %{model: model, effort: effort}}
    end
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

  defp key(scope, what), do: elem(@scopes[scope][what], 1)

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
