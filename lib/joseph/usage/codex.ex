defmodule Joseph.Usage.Codex do
  @moduledoc """
  What Codex says about the ChatGPT plan's Codex allowance.

  There are two sources. Each gives `{:ok, answer}` for
  `Joseph.Usage.record/3`, `:none` when it has nothing to say, or
  `{:error, kind}`. An answer with any part that does not match the shape
  below is refused whole, so a change of shape gives an error and never a
  figure put in the wrong place, nor windows taken away.

    * Codex's app server (`app_server`). `codex app-server` speaks JSON-RPC
      on its standard input and output, and `account/rateLimits/read`
      answers with the account's limits: for each limit a `primary` and a
      `secondary` window with `usedPercent`, `windowDurationMins` and
      `resetsAt` in Unix seconds, and the plan; and for the account its
      `accountId` and `ordinaryUsageAllowed`, which is false when the
      account may not use the plan's allowance now, whatever the figures
      say. The request uses no allowance. Codex prints the protocol's
      schema itself (`codex app-server generate-json-schema`, where the
      answer is `GetAccountRateLimitsResponse`) and marks the app server
      experimental. See `Joseph.Usage.Codex.AppServer`.

    * The sessions' rollout files (`rollout`). Codex writes the same
      limits, as the model's API returned them, in a `token_count` event
      after each request, so a working session gives fresh figures with
      nothing asked. The newest rollout files are read here. Their format
      is not a documented interface.

  On ChatGPT Plus the two windows are five hours and a week, and every
  Codex model draws on the same allowance.
  """

  alias Joseph.Harness.Codex.Transcript
  alias Joseph.Usage
  alias Joseph.Usage.Codex.AppServer

  @harness "codex"

  # How much of the end of a rollout file is read, and how old a file can
  # be and still have a figure about a window that has not reset: the
  # longest window Codex has is thirty days.
  @tail 256 * 1024
  @oldest 31 * 86_400

  @doc """
  What each source has now, as `{source, result}` pairs.

  Options: `:app_server` (false leaves the app server out), `:sessions`
  (the folder of rollout files), `:stored` (the time of each source's
  stored answer, by source: rollout files older than the rollouts' are
  not read) and whatever `AppServer.read/1` takes.
  """
  def collect(opts \\ []) do
    sessions = Keyword.get_lazy(opts, :sessions, &Transcript.sessions_dir/0)
    since = opts |> Keyword.get(:stored, %{}) |> Map.get("rollout")

    asked =
      if Keyword.get(opts, :app_server, true),
        do: [{"app_server", Usage.safely("asking Codex's app server", fn -> ask(opts) end)}],
        else: []

    asked ++
      [
        {"rollout",
         Usage.safely("reading Codex's session files", fn -> read_rollouts(sessions, since) end)}
      ]
  end

  defp ask(opts) do
    case AppServer.read(opts) do
      {:ok, response} -> rate_limits(response, DateTime.utc_now())
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The answer in what `account/rateLimits/read` returned, taken at
  `observed_at`. The limits are `rateLimitsByLimitId` when it has any, and
  otherwise `rateLimits`; both must be readable. An answer with no window
  at all is refused too, since that is more likely a change of shape than
  a plan with no limits.
  """
  def rate_limits(%{} = response, %DateTime{} = observed_at) do
    allowed = response["ordinaryUsageAllowed"]
    account = response["accountId"]
    by_id = response["rateLimitsByLimitId"]

    with true <- (is_nil(allowed) or is_boolean(allowed)) and text_or_nil?(account),
         {:ok, single} <- limit(response["rateLimits"], nil),
         {:ok, listed} <- by_id(by_id),
         snapshots = if(listed == [], do: [single], else: listed),
         readings = Enum.flat_map(snapshots, & &1.readings),
         [_ | _] <- readings,
         true <- unique_keys?(readings) do
      {:ok,
       %{
         observed_at: observed_at,
         readings: Enum.sort_by(readings, & &1.key),
         account: account,
         plan: plan(snapshots),
         allowed: allowed
       }}
    else
      _ -> {:error, :unexpected_shape}
    end
  end

  def rate_limits(_response, _observed_at), do: {:error, :unexpected_shape}

  defp by_id(nil), do: {:ok, []}

  defp by_id(%{} = by_id) do
    by_id
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {id, snapshot}, {:ok, acc} ->
      case limit(snapshot, id) do
        {:ok, limit} -> {:cont, {:ok, acc ++ [limit]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp by_id(_by_id), do: :error

  # The plan of the limit for the whole plan, or failing that of any.
  defp plan(snapshots) do
    whole = Enum.find(snapshots, &(&1.id in [nil, "codex"]))
    (whole && whole.plan) || Enum.find_value(snapshots, & &1.plan)
  end

  defp unique_keys?(readings) do
    keys = Enum.map(readings, & &1.key)
    Enum.uniq(keys) == keys
  end

  @doc """
  One limit, from the app server (`usedPercent`) or from a rollout file
  (`used_percent`): `{:ok, %{id:, plan:, readings:}}`, or `:error` when
  any part of it does not have the shape it should. `id` is the key the
  limit had in `rateLimitsByLimitId`, if any.
  """
  def limit(%{} = snapshot, id_key) do
    id = field(snapshot, "limitId", "limit_id")
    name = field(snapshot, "limitName", "limit_name")
    plan = field(snapshot, "planType", "plan_type")
    model = snapshot["normalModelSlug"]

    with true <- Enum.all?([id, name, plan, model, id_key], &text_or_nil?/1),
         id = id || id_key,
         {prefix, label_prefix} = prefix(id, name),
         {:ok, readings} <- windows(snapshot, prefix, label_prefix, model) do
      {:ok, %{id: id, plan: plan, readings: readings}}
    else
      _ -> :error
    end
  end

  def limit(_snapshot, _id_key), do: :error

  defp prefix(id, _name) when id in [nil, "codex"], do: {"", ""}
  defp prefix(id, name), do: {id <> ":", (name || id) <> " · "}

  defp windows(snapshot, prefix, label_prefix, model) do
    Enum.reduce_while(["primary", "secondary"], {:ok, []}, fn slot, {:ok, acc} ->
      case window(snapshot[slot], slot) do
        :none ->
          {:cont, {:ok, acc}}

        {:ok, reading} ->
          reading = %{
            reading
            | key: prefix <> reading.key,
              label: label_prefix <> reading.label,
              model: model
          }

          {:cont, {:ok, acc ++ [reading]}}

        :error ->
          {:halt, :error}
      end
    end)
  end

  # A window is null when the limit has no such window. One that is there
  # needs a figure, and a reset or a length to say when it is over.
  defp window(nil, _slot), do: :none

  defp window(%{} = window, slot) do
    used = field(window, "usedPercent", "used_percent")
    minutes = field(window, "windowDurationMins", "window_minutes")
    resets = field(window, "resetsAt", "resets_at")

    with true <- is_number(used) and used >= 0,
         true <- is_nil(minutes) or (is_integer(minutes) and minutes > 0),
         {:ok, resets_at} <- instant(resets),
         true <- minutes != nil or resets_at != nil do
      {key, label} = window_name(minutes, slot)

      {:ok,
       %{
         key: key,
         label: label,
         model: nil,
         window_minutes: minutes,
         used_percent: used / 1,
         resets_at: resets_at
       }}
    else
      _ -> :error
    end
  end

  defp window(_window, _slot), do: :error

  @doc """
  The answer in the last `token_count` event with limits in the newest
  rollout file under `sessions` that has one. Files older than `since`
  (the time of the answer already stored), or than the longest window,
  cannot give a newer figure and are not read.
  """
  def read_rollouts(sessions, since \\ nil) do
    oldest = System.os_time(:second) - @oldest
    since = if since, do: max(DateTime.to_unix(since), oldest), else: oldest

    sessions
    |> Path.join("*/*/*/rollout-*.jsonl")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} when mtime >= since -> [{mtime, path}]
        _ -> []
      end
    end)
    |> Enum.sort(:desc)
    |> Enum.reduce_while(:none, fn {_mtime, path}, :none ->
      case path |> tail() |> rollout() do
        :none -> {:cont, :none}
        found -> {:halt, found}
      end
    end)
  end

  @doc """
  The answer in the last line of `text`, the end of a rollout file, that
  is a `token_count` event with limits; `:none` when there is none. A
  line that is not JSON is passed over, since the first line of the end
  of a file is cut and the last may be half written; a `token_count`
  event whose limits cannot be read is an error.
  """
  def rollout(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.reduce_while(:none, fn line, :none ->
      with true <- String.contains?(line, ~s("rate_limits")),
           {:ok, %{"payload" => %{"type" => "token_count", "rate_limits" => limits}} = event} <-
             Jason.decode(line),
           true <- limits != nil do
        {:halt, token_count(event, limits)}
      else
        _ -> {:cont, :none}
      end
    end)
  end

  defp token_count(event, limits) do
    with stamp when is_binary(stamp) <- event["timestamp"],
         {:ok, observed_at, _offset} <- DateTime.from_iso8601(stamp),
         {:ok, %{readings: [_ | _] = readings, plan: plan}} <- limit(limits, nil) do
      {:ok, %{observed_at: observed_at, readings: readings, plan: plan}}
    else
      _ -> {:error, :unexpected_shape}
    end
  end

  defp tail(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, max(size - @tail, 0), @tail) do
          {:ok, tail} when is_binary(tail) -> tail
          _ -> ""
        end
      after
        File.close(file)
      end
    else
      _ -> ""
    end
  end

  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)

  defp field(map, camel, snake) do
    case map do
      %{^camel => value} when not is_nil(value) -> value
      _ -> map[snake]
    end
  end

  # A window is named for its length, so that the same one has the same
  # name in both harnesses.
  defp window_name(300, _slot), do: {"five_hour", "5-hour"}
  defp window_name(1_440, _slot), do: {"one_day", "Daily"}
  defp window_name(10_080, _slot), do: {"seven_day", "Weekly"}
  defp window_name(43_200, _slot), do: {"thirty_day", "30-day"}

  defp window_name(minutes, _slot) when is_integer(minutes) do
    label =
      cond do
        rem(minutes, 1_440) == 0 -> "#{div(minutes, 1_440)}-day"
        rem(minutes, 60) == 0 -> "#{div(minutes, 60)}-hour"
        true -> "#{minutes}-minute"
      end

    {"#{minutes}m", label}
  end

  defp window_name(nil, slot), do: {slot, String.capitalize(slot)}

  defp instant(nil), do: {:ok, nil}

  defp instant(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> {:ok, at}
      _ -> :error
    end
  end

  defp instant(_other), do: :error

  @doc "The harness these figures are for."
  def harness, do: @harness
end
