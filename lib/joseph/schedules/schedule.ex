defmodule Joseph.Schedules.Schedule do
  @moduledoc """
  One schedule, read from a file in the vault's `schedules/` folder.

  The file is named `<id>.md`. Its YAML front matter says when the
  schedule fires and what a firing does, and the text below it is the
  brief or message that a firing sends:

      ---
      when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
      tz: America/Toronto
      action: new-session        # new-session | send-to-session
      workspace: { type: repo, repo: shop }
      harness: claude-code
      model: opus                # or default; leave out for the configured default
      effort: high
      overlap: skip              # skip | queue | parallel
      missed: run-once           # skip | run-once | run-all
      report: digest             # digest | interrupt | silent-unless-attention
      ---
      Check for outdated packages and open a PR if the tests pass.

  Exactly one of `when`, `every` and `at` is needed, and so is the text.

  `when` is a cron expression (`Joseph.Schedules.Cron`) and `at` a date
  and time, and both are times on the clock in the zone `tz`, which is an
  IANA name. The schedule keeps that zone: `0 21 * * *` with `tz:
  America/Toronto` fires at 21:00 in Toronto all year, whatever zone the
  server's machine or the user's browser is in. An `at` that ends in `Z`
  (`2026-12-20T14:00:00Z`) is an instant in UTC and `every` is an
  interval, and `tz` means nothing to either.

  Everything else has a default: `tz` is `Etc/UTC`, `action` is
  `new-session`, `overlap` is `skip`, `missed` is `run-once`, `report` is
  `digest` and `paused` is `false`. `harness` and `workspace` default to
  what the delegation policy says when the schedule fires, and `model`
  and `effort` to the configured defaults, as for `start_task`; the word
  `default` leaves either to the harness. With
  `action: send-to-session`, `session` names the session that gets the
  text, and `workspace`, `harness`, `model` and `effort` are not allowed.
  Whether the harness takes the model and effort is not for the file to
  say, since the harnesses are configuration: see
  `Joseph.Schedules.problem/1`. An `id` may be
  given, and then it has to match the file's name. A key that is not
  listed here is a mistake, so a misspelt one does not pass unnoticed.

  A `repo` workspace may name a `lane`, `branch` or `direct`, as
  `start_task` does: `workspace: { type: repo, repo: notes, lane: direct }`.
  Without one, the schedule's tasks take the lane the repository's git
  mode gives a task that names none, which in `mixed` is the branch lane.
  The direct lane takes no `branch`, and no other type of workspace has a
  lane.

  A `when` has to be an expression cron understands and a `tz` a zone the
  time zone database has (`Joseph.Schedules.Zone`), so a file that passes
  here can be given a next firing (`Joseph.Schedules.Timing`).
  """

  @actions ~w(new-session send-to-session)
  @overlap ~w(skip queue parallel)
  @missed ~w(skip run-once run-all)
  @report ~w(digest interrupt silent-unless-attention)
  @workspace_types ~w(scratch repo named none)
  @lanes ~w(branch direct)
  @keys ~w(id when every at tz action session workspace harness model effort overlap missed report paused)

  @enforce_keys [:id, :trigger, :prompt]
  defstruct [
    :id,
    :trigger,
    :prompt,
    :session,
    :workspace,
    :harness,
    :model,
    :effort,
    :version,
    tz: "Etc/UTC",
    action: "new-session",
    overlap: "skip",
    missed: "run-once",
    report: "digest",
    paused: false
  ]

  @typedoc """
  `trigger` is `{:cron, expression}`, `{:every, seconds}`,
  `{:at, naive_datetime}`, a time on the clock in `tz`, or
  `{:at, datetime}`, an instant in UTC.
  `workspace` is what `Joseph.Tasks.delegate/2` takes, or `nil`. `version`
  is a short hash of the file, which changes when the file does.
  """
  @type t :: %__MODULE__{}

  @doc "Whether `id` can name a schedule: lower-case letters, digits, `-` and `_`."
  def valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/, id)

  @doc """
  Reads the schedule `id` from the text of its file. Returns
  `{:ok, schedule}` or `{:error, problems}`, a list with every problem
  found, each a sentence that names the key at fault.
  """
  def parse(id, text) when is_binary(id) and is_binary(text) do
    with :ok <- check_id(id),
         {:ok, yaml, body} <- split(text),
         {:ok, data} <- read_yaml(yaml) do
      action = one_of(data, "action", @actions, "new-session")

      fields = [
        id: same_id(data, id),
        trigger: trigger(data),
        tz: zone(data),
        action: action,
        session: session(data, action),
        workspace: workspace(data, action),
        harness: harness(data, action),
        model: setting(data, "model", action),
        effort: setting(data, "effort", action),
        overlap: one_of(data, "overlap", @overlap, "skip"),
        missed: one_of(data, "missed", @missed, "run-once"),
        report: one_of(data, "report", @report, "digest"),
        paused: boolean(data, "paused", false),
        prompt: prompt(body)
      ]

      unknown = for key <- Map.keys(data), key not in @keys, do: unknown(key)

      case unknown ++ for({_field, {:error, problem}} <- fields, do: problem) do
        [] ->
          values = for {field, {:ok, value}} <- fields, do: {field, value}
          {:ok, struct!(__MODULE__, [version: version(text)] ++ values)}

        problems ->
          {:error, problems}
      end
    end
  end

  @doc """
  The settings of the tasks a file starts, read from its front matter as
  a `new-session` schedule's are: `workspace`, `harness`, `model`,
  `effort` and `report`, each `{:ok, value}` or `{:error, problem}`. A
  subscription that starts tasks takes the same keys
  (`Joseph.Subscriptions.Subscription`).
  """
  def task_fields(data) when is_map(data) do
    action = {:ok, "new-session"}

    [
      workspace: workspace(data, action),
      harness: harness(data, action),
      model: setting(data, "model", action),
      effort: setting(data, "effort", action),
      report: one_of(data, "report", @report, "digest")
    ]
  end

  defp check_id(id) do
    if valid_id?(id) do
      :ok
    else
      {:error,
       [
         "the name #{inspect(id)} cannot be a schedule's ID: use lower-case letters, " <>
           "digits, - and _, starting with a letter or digit"
       ]}
    end
  end

  defp split(text) do
    case Regex.run(~r/\A---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n(.*))?\z/s, text) do
      [_, yaml] -> {:ok, yaml, ""}
      [_, yaml, body] -> {:ok, yaml, body}
      nil -> {:error, ["the file must begin with front matter between two lines of ---"]}
    end
  end

  defp read_yaml(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{} = data} -> {:ok, data}
      {:ok, nil} -> {:ok, %{}}
      {:ok, _other} -> {:error, ["the front matter must be a mapping of keys to values"]}
      {:error, error} -> {:error, ["front matter: " <> Exception.message(error)]}
    end
  end

  # YAML allows a key that is a number, a list or a mapping (`? [a, b]`),
  # which has no text of its own to name.
  defp unknown(key) when is_binary(key) do
    "#{key} is not a key a schedule has (the keys are #{Enum.join(@keys, ", ")})"
  end

  defp unknown(_key) do
    "every key must be a word (the keys are #{Enum.join(@keys, ", ")})"
  end

  defp same_id(data, id) do
    case Map.get(data, "id", id) do
      ^id -> {:ok, id}
      other -> {:error, "id is #{inspect(other)}, but the file's name makes it #{inspect(id)}"}
    end
  end

  defp trigger(data) do
    case Map.take(data, ~w(when every at)) |> Map.to_list() do
      [{"when", value}] ->
        cron(value)

      [{"every", value}] ->
        every(value)

      [{"at", value}] ->
        at(value)

      [] ->
        {:error, "one of when, every and at is needed, to say when the schedule fires"}

      several ->
        {:error, "only one of #{Enum.map_join(several, ", ", &elem(&1, 0))} may be given"}
    end
  end

  defp cron(value) when is_binary(value) do
    fields = String.split(value)

    case Joseph.Schedules.Cron.parse(value) do
      {:ok, _cron} -> {:ok, {:cron, Enum.join(fields, " ")}}
      {:error, problem} -> not_cron(value, problem)
    end
  end

  defp cron(value), do: not_cron(value, nil)

  defp not_cron(value, problem) do
    {:error,
     "when must be a cron expression of five fields, such as \"0 7 * * MON\", " <>
       "not #{inspect(value)}" <> if(problem, do: ": #{problem}", else: "")}
  end

  @units %{"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}

  defp every(value) do
    with true <- is_binary(value),
         [_, number, unit] <- Regex.run(~r/\A(\d+)([smhd])\z/, value),
         seconds when seconds > 0 <- String.to_integer(number) * @units[unit] do
      {:ok, {:every, seconds}}
    else
      _ -> {:error, "every must be a time such as 6h, 30m or 1d, not #{inspect(value)}"}
    end
  end

  # A time on the clock in the schedule's zone, which carries no offset of
  # its own, or an instant in UTC, which ends in Z.
  defp at(value) do
    with true <- is_binary(value),
         [_, date, time, seconds, utc] <-
           Regex.run(~r/\A(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2}|)(Z|)\z/, value),
         {:ok, at} <-
           NaiveDateTime.from_iso8601(
             "#{date}T#{time}#{if seconds == "", do: ":00", else: seconds}"
           ) do
      {:ok, {:at, if(utc == "Z", do: DateTime.from_naive!(at, "Etc/UTC"), else: at)}}
    else
      _ ->
        {:error,
         "at must be a date and time such as 2026-12-20T09:00, with no offset " <>
           "(tz says which zone it is in), or an instant in UTC such as " <>
           "2026-12-20T14:00:00Z, not #{inspect(value)}"}
    end
  end

  defp zone(data) do
    value = Map.get(data, "tz", "Etc/UTC")

    if Joseph.Schedules.Zone.valid?(value) do
      {:ok, value}
    else
      {:error,
       "tz must be the name of a time zone in the IANA database, such as " <>
         "America/Toronto, not #{inspect(value)}"}
    end
  end

  defp session(data, {:ok, "send-to-session"}) do
    case data["session"] do
      value when is_binary(value) and value != "" ->
        {:ok, value}

      nil ->
        {:error, "session is needed with action: send-to-session, to say which session"}

      other ->
        {:error, "session must be the name or ID of a session, not #{inspect(other)}"}
    end
  end

  defp session(data, _action), do: only_for(data, "session", "send-to-session")

  defp harness(data, {:ok, "send-to-session"}), do: only_for(data, "harness", "new-session")

  defp harness(data, _action) do
    case data["harness"] do
      nil -> {:ok, nil}
      value when is_binary(value) and value != "" -> {:ok, value}
      other -> {:error, "harness must be the name of a harness, not #{inspect(other)}"}
    end
  end

  defp setting(data, key, {:ok, "send-to-session"}), do: only_for(data, key, "new-session")

  defp setting(data, key, _action) do
    case data[key] do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "#{key} must be a name such as default, not an empty string"}
          value -> {:ok, value}
        end

      other ->
        {:error, "#{key} must be a name such as default, not #{inspect(other)}"}
    end
  end

  defp workspace(data, {:ok, "send-to-session"}), do: only_for(data, "workspace", "new-session")

  defp workspace(data, _action) do
    case data["workspace"] do
      nil ->
        {:ok, nil}

      %{"type" => "repo", "repo" => repo} = spec when is_binary(repo) and repo != "" ->
        with :ok <- workspace_keys(spec, ~w(type repo branch lane)),
             {:ok, branch} <- workspace_string(spec, "branch"),
             {:ok, lane} <- lane(spec["lane"], branch) do
          {:ok, compact(%{type: "repo", repo: repo, branch: branch, lane: lane})}
        end

      %{"type" => "repo"} ->
        {:error, "workspace.repo is needed with type: repo, to name the repository"}

      %{"type" => "named", "name" => name} = spec when is_binary(name) and name != "" ->
        with :ok <- workspace_keys(spec, ~w(type name)), do: {:ok, %{type: "named", name: name}}

      %{"type" => "named"} ->
        {:error, "workspace.name is needed with type: named"}

      %{"type" => type} = spec when type in ~w(scratch none) ->
        with :ok <- workspace_keys(spec, ~w(type)), do: {:ok, %{type: type}}

      %{"type" => type} ->
        {:error,
         "workspace.type must be one of #{Enum.join(@workspace_types, ", ")}, not #{inspect(type)}"}

      other ->
        {:error, "workspace must be a mapping with a type, not #{inspect(other)}"}
    end
  end

  # Whether the repository's git mode allows the lane is not for the file
  # to say, since the mode can change: see `Joseph.Schedules.problem/1`.
  defp lane(nil, _branch), do: {:ok, nil}

  defp lane("direct", branch) when branch != nil,
    do: {:error, "workspace: " <> Joseph.Workspaces.explain(:branch_on_direct_lane)}

  defp lane(lane, _branch) when lane in @lanes, do: {:ok, lane}

  defp lane(other, _branch),
    do: {:error, "workspace." <> Joseph.Workspaces.explain({:invalid_lane, other})}

  defp workspace_keys(spec, allowed) do
    case Map.keys(spec) -- allowed do
      [] -> :ok
      extra -> {:error, "workspace of type #{spec["type"]} has no #{Enum.join(extra, ", ")}"}
    end
  end

  defp workspace_string(spec, key) do
    case spec[key] do
      nil -> {:ok, nil}
      value when is_binary(value) and value != "" -> {:ok, value}
      other -> {:error, "workspace.#{key} must be a string, not #{inspect(other)}"}
    end
  end

  defp compact(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp only_for(data, key, action) do
    if Map.has_key?(data, key),
      do: {:error, "#{key} only goes with action: #{action}"},
      else: {:ok, nil}
  end

  defp one_of(data, key, allowed, default) do
    value = Map.get(data, key, default)

    if value in allowed,
      do: {:ok, value},
      else: {:error, "#{key} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}
  end

  defp boolean(data, key, default) do
    case Map.get(data, key, default) do
      value when is_boolean(value) -> {:ok, value}
      other -> {:error, "#{key} must be true or false, not #{inspect(other)}"}
    end
  end

  defp prompt(body) do
    case String.trim(body) do
      "" -> {:error, "the text below the front matter is missing: it is what a firing sends"}
      prompt -> {:ok, prompt}
    end
  end

  defp version(text) do
    :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  end
end
