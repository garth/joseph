defmodule Joseph.Usage.Codex do
  @moduledoc """
  What Codex says about the ChatGPT plan's Codex allowance.

  There are two sources.

    * Codex's app server (`app_server`). `codex app-server` speaks JSON-RPC
      on its standard input and output, and `account/rateLimits/read`
      answers with the account's limits: for each limit a `primary` and a
      `secondary` window with `usedPercent`, `windowDurationMins` and
      `resetsAt` in Unix seconds, and the plan. The request uses no
      allowance. Codex prints the protocol's schema itself
      (`codex app-server generate-json-schema`) and marks the app server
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

  # How many of the newest rollout files are looked at, and how much of
  # the end of each.
  @newest 5
  @tail 256 * 1024

  @doc """
  The readings each source has now, as a list of maps with `:readings`,
  `:observed_at` and `:replaces` for `Joseph.Usage.record/3`.

  Options: `:app_server` (false leaves the app server out), `:sessions`
  (the folder of rollout files) and whatever `AppServer.read/1` takes.
  """
  def collect(opts \\ []) do
    sessions = Keyword.get_lazy(opts, :sessions, &Transcript.sessions_dir/0)

    asked =
      if Keyword.get(opts, :app_server, true) do
        Usage.safely("asking Codex's app server", nil, fn -> ask(opts) end)
      end

    rollouts =
      Usage.safely("reading Codex's session files", nil, fn -> read_rollouts(sessions) end)

    Enum.reject([asked, rollouts], &is_nil/1)
  end

  # The app server's answer is everything Codex knows, so it takes the
  # place of what it and the rollouts gave before. An answer with no
  # window in it is more likely one whose shape has changed than a plan
  # with no limits, so it is passed over and replaces nothing.
  defp ask(opts) do
    with {:ok, response} <- AppServer.read(opts),
         observed_at = DateTime.utc_now(),
         [_ | _] = readings <- rate_limits(response, observed_at) do
      %{readings: readings, observed_at: observed_at, replaces: ["app_server", "rollout"]}
    else
      _ -> nil
    end
  end

  @doc """
  The limits in the answer to `account/rateLimits/read`, taken at
  `observed_at`.
  """
  def rate_limits(response, observed_at)

  def rate_limits(%{} = response, %DateTime{} = observed_at) do
    snapshots =
      case response["rateLimitsByLimitId"] do
        %{} = by_id when map_size(by_id) > 0 -> Map.values(by_id)
        _ -> List.wrap(response["rateLimits"])
      end

    snapshots
    |> Enum.flat_map(&snapshot(&1, observed_at, "app_server"))
    |> Enum.uniq_by(& &1.key)
    |> Enum.sort_by(& &1.key)
  end

  def rate_limits(_response, _observed_at), do: []

  @doc """
  The windows of one limit, from the app server (`usedPercent`) or from a
  rollout file (`used_percent`).
  """
  def snapshot(%{} = snapshot, %DateTime{} = observed_at, source) do
    id = text(field(snapshot, "limitId", "limit_id"))
    name = text(field(snapshot, "limitName", "limit_name"))
    plan = text(field(snapshot, "planType", "plan_type"))
    model = text(snapshot["normalModelSlug"])

    {prefix, label_prefix} =
      if id in [nil, "codex"], do: {"", ""}, else: {id <> ":", (name || id) <> " · "}

    for slot <- ["primary", "secondary"],
        %{} = window <- [snapshot[slot]],
        used = field(window, "usedPercent", "used_percent"),
        is_number(used) do
      minutes = field(window, "windowDurationMins", "window_minutes")
      {key, label} = window_name(minutes, slot)

      %{
        key: prefix <> key,
        label: label_prefix <> label,
        model: model,
        window_minutes: if(is_integer(minutes), do: minutes),
        used_percent: used / 1,
        resets_at: instant(field(window, "resetsAt", "resets_at")),
        observed_at: observed_at,
        source: source,
        plan: plan
      }
    end
  end

  def snapshot(_snapshot, _observed_at, _source), do: []

  @doc """
  The limits in the last `token_count` event of the newest rollout file
  under `sessions` that has any, or nil.
  """
  def read_rollouts(sessions) do
    sessions
    |> Path.join("*/*/*/rollout-*.jsonl")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} -> [{mtime, path}]
        _ -> []
      end
    end)
    |> Enum.sort(:desc)
    |> Enum.take(@newest)
    |> Enum.find_value(fn {_mtime, path} -> path |> tail() |> rollout() end)
  end

  @doc """
  The limits in the last line of `text`, the end of a rollout file, that
  has any: a map with `:readings`, `:observed_at` and `:replaces`, or nil.
  """
  def rollout(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      with true <- String.contains?(line, ~s("rate_limits")),
           {:ok, %{"timestamp" => stamp, "payload" => %{"rate_limits" => %{} = limits}}}
           when is_binary(stamp) <- Jason.decode(line),
           {:ok, observed_at, _offset} <- DateTime.from_iso8601(stamp),
           [_ | _] = readings <- snapshot(limits, observed_at, "rollout") do
        %{readings: readings, observed_at: observed_at, replaces: []}
      else
        _ -> nil
      end
    end)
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

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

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

  defp window_name(minutes, _slot) when is_integer(minutes) and minutes > 0 do
    label =
      cond do
        rem(minutes, 1_440) == 0 -> "#{div(minutes, 1_440)}-day"
        rem(minutes, 60) == 0 -> "#{div(minutes, 60)}-hour"
        true -> "#{minutes}-minute"
      end

    {"#{minutes}m", label}
  end

  defp window_name(_minutes, slot), do: {slot, String.capitalize(slot)}

  defp instant(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp instant(_other), do: nil

  @doc "The harness these figures are for."
  def harness, do: @harness
end
