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

  This is the first part of the design in `docs/subscriptions-plan.md`,
  and only `action: notify` is built: each message is turned into a
  notification to the user's devices, by the reader `format` names
  (`nut`, `Joseph.Subscriptions.NUT`). The actions that start a task or
  wake a session are refused until they are built, so that a file
  written for them does nothing by surprise.

  `topic` and `action` are required, and `format` with `notify`. `rate`
  is the most
  notifications in any hour (default `12/h`); those over it wait, and
  only the latest of each kind is sent when the hour allows. `paused:
  true` stops the subscription without removing it. The note below the
  front matter may be empty. An `id` may be given, and then it has to
  match the file's name. A key not listed here is a mistake.
  """

  @actions ~w(notify)
  @later_actions ~w(new-session send-to-session)
  @formats ~w(nut)
  @keys ~w(id topic action format rate paused)

  @enforce_keys [:id, :topics, :action]
  defstruct [
    :id,
    :topics,
    :action,
    :format,
    :version,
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

      fields = [
        id: same_id(data, id),
        topics: topics(data),
        action: action,
        format: format(data, action),
        rate: rate(data),
        paused: boolean(data, "paused", false)
      ]

      unknown = for key <- Map.keys(data), key not in @keys, do: unknown(key)

      case unknown ++ for({_field, {:error, problem}} <- fields, do: problem) do
        [] ->
          values = for {field, {:ok, value}} <- fields, do: {field, value}

          {:ok,
           struct!(
             __MODULE__,
             [version: version(text), text: String.trim(body)] ++ values
           )}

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
        {:error, "action: #{action} is not built yet: the only action so far is notify"}

      nil ->
        {:error, "action is needed: the only action so far is notify"}

      other ->
        {:error, "action must be notify, not #{inspect(other)}"}
    end
  end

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
            {:error,
             "rate must be a number of notifications an hour, such as 12/h, not #{inspect(text)}"}
        end

      other ->
        {:error,
         "rate must be a number of notifications an hour, such as 12/h, not #{inspect(other)}"}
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
