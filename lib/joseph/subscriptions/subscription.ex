defmodule Joseph.Subscriptions.Subscription do
  @moduledoc """
  One subscription, read from a file in the vault's `subscriptions/`
  folder: an MQTT topic filter and what to do when a message arrives on
  a topic it matches.

  The file is named `<id>.md`, with YAML front matter and, below it, a
  note on what the subscription is for:

      ---
      topic: home/storage/alerts/ups   # or a list of filters
      action: notify
      format: nut
      rate: 12/h
      ---
      Tell me when the UPS changes state.

  This is part of the design in `docs/subscriptions-plan.md`. Two
  actions are built. With `action: notify` each message is turned into a
  notification to the user's devices, by the reader `format` names
  (`nut`, `Joseph.Subscriptions.NUT`). With `action: new-session` a
  message, or a burst of them, starts a task whose brief is the text
  below the front matter (`Joseph.Subscriptions.Starter`):

      ---
      topic: example/scale/+/reading
      action: new-session
      settle: 20s
      rate: 6/h
      workspace: { type: repo, repo: training, lane: direct }
      report: silent-unless-attention
      ---
      Import the new readings and say what changed.

  It takes `workspace`, `harness`, `model`, `effort` and `report` as a
  schedule does (`Joseph.Schedules.Schedule.task_fields/1`), and
  `settle`: how long the topic has to be quiet before the task starts
  (seconds or minutes, such as `20s`, at most `2m`, and none by
  default). The action that wakes a session is refused until it is
  built, so that a file written for it does nothing by surprise.

  `topic` and `action` are required, `format` with `notify`, and the
  text with `new-session`. `rate` is the most notifications, or the most
  starts, in any hour (default `12/h`). Notifications over it wait, and
  only the latest of each kind is sent when the hour allows; messages
  that would start a task over it are dropped. `paused: true` stops the
  subscription without removing it. An `id` may be given, and then it
  has to match the file's name. A key not listed here is a mistake.
  """

  @actions ~w(notify new-session)
  @later_actions ~w(send-to-session)
  @formats ~w(nut)
  @task_keys ~w(workspace harness model effort report settle)
  @keys ~w(id topic action format rate paused) ++ @task_keys
  @max_settle 120

  @enforce_keys [:id, :topics, :action]
  defstruct [
    :id,
    :topics,
    :action,
    :format,
    :version,
    :workspace,
    :harness,
    :model,
    :effort,
    :report,
    settle: 0,
    rate: 12,
    paused: false,
    text: ""
  ]

  @type t :: %__MODULE__{}

  alias Joseph.Subscriptions.Topic

  @doc "Whether `id` can name a subscription: lower-case letters, digits, `-` and `_`."
  def valid_id?(id), do: is_binary(id) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/, id)

  @doc """
  Reads the subscription `id` from the text of its file. Returns
  `{:ok, subscription}` or `{:error, problems}`, every problem found,
  each a sentence that names the key at fault.
  """
  def parse(id, text) when is_binary(id) and is_binary(text) do
    with :ok <- check_id(id),
         {:ok, yaml, body} <- split(text),
         {:ok, data} <- read_yaml(yaml) do
      action = action(data)

      fields =
        [
          id: same_id(data, id),
          topics: topics(data),
          action: action,
          format: format(data, action),
          rate: rate(data),
          paused: boolean(data, "paused", false),
          text: text(body, action)
        ] ++ task(data, action)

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

  defp check_id(id) do
    if valid_id?(id),
      do: :ok,
      else: {:error, ["the file's name must be lower-case letters, digits, - and _, then .md"]}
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
    "#{key} is not a key a subscription has (the keys are #{Enum.join(@keys, ", ")})"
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

  defp topics(data) do
    case Map.get(data, "topic") do
      nil ->
        {:error, "topic is needed: the MQTT topic filter, or a list of them, to listen to"}

      filter when is_binary(filter) ->
        filters([filter])

      [_ | _] = filters ->
        filters(filters)

      other ->
        {:error, "topic must be a topic filter or a list of them, not #{inspect(other)}"}
    end
  end

  defp filters(filters) do
    case Enum.reject(filters, &Topic.valid_filter?/1) do
      [] ->
        {:ok, Enum.uniq(filters)}

      bad ->
        {:error,
         "topic has filters a subscription may not use: #{Enum.map_join(bad, ", ", &inspect/1)} " <>
           "(+ and # only as whole levels, # only at the end, not # alone and not a $ topic)"}
    end
  end

  defp action(data) do
    case Map.get(data, "action") do
      action when action in @actions ->
        {:ok, action}

      action when action in @later_actions ->
        {:error, "action: #{action} is not built yet: the actions are notify and new-session"}

      nil ->
        {:error, "action is needed: notify or new-session"}

      other ->
        {:error, "action must be notify or new-session, not #{inspect(other)}"}
    end
  end

  # The settings of the task a message starts, which only that action takes.
  defp task(data, {:ok, "new-session"}),
    do: Joseph.Schedules.Schedule.task_fields(data) ++ [settle: settle(data)]

  defp task(data, _action) do
    for key <- @task_keys, Map.has_key?(data, key) do
      {String.to_existing_atom(key), {:error, "#{key} only goes with action: new-session"}}
    end
  end

  defp settle(data) do
    with value when is_binary(value) <- Map.get(data, "settle", "0s"),
         [_, number, unit] <- Regex.run(~r/\A(\d{1,3})([sm])\z/, value),
         seconds when seconds <= @max_settle <-
           String.to_integer(number) * if(unit == "m", do: 60, else: 1) do
      {:ok, seconds}
    else
      _ ->
        {:error,
         "settle must be a time in seconds or minutes, such as 20s, at most 2m, " <>
           "not #{inspect(data["settle"])}"}
    end
  end

  defp text(body, {:ok, "new-session"}) do
    case String.trim(body) do
      "" -> {:error, "the text below the front matter is missing: it is the task's brief"}
      text -> {:ok, text}
    end
  end

  defp text(body, _action), do: {:ok, String.trim(body)}

  defp format(data, {:ok, "notify"}) do
    case Map.get(data, "format") do
      format when format in @formats ->
        {:ok, format}

      nil ->
        {:error, "format is needed with action: notify (#{Enum.join(@formats, ", ")})"}

      other ->
        {:error, "format must be one of #{Enum.join(@formats, ", ")}, not #{inspect(other)}"}
    end
  end

  defp format(data, _action) do
    if Map.has_key?(data, "format"),
      do: {:error, "format only goes with action: notify"},
      else: {:ok, nil}
  end

  defp rate(data) do
    case Map.get(data, "rate", "12/h") do
      text when is_binary(text) ->
        case Regex.run(~r/\A\s*(\d{1,4})\s*\/\s*h\s*\z/, text) do
          [_, count] when count not in ["0", "00", "000", "0000"] ->
            {:ok, String.to_integer(count)}

          _ ->
            {:error, "rate must be a number an hour, such as 12/h, not #{inspect(text)}"}
        end

      other ->
        {:error, "rate must be a number an hour, such as 12/h, not #{inspect(other)}"}
    end
  end

  defp boolean(data, key, default) do
    case Map.get(data, key, default) do
      value when is_boolean(value) -> {:ok, value}
      other -> {:error, "#{key} must be true or false, not #{inspect(other)}"}
    end
  end

  defp version(text) do
    :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  end
end
