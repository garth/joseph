defmodule Joseph.Usage.ClaudeCode do
  @moduledoc """
  What Claude Code says about the Claude subscription's limits.

  There are two sources, and neither costs anything to read.

    * The status line (`status_line`). Claude Code passes `rate_limits` to
      a status line command: `five_hour` and `seven_day`, each with
      `used_percentage` and `resets_at` in Unix seconds. This is in Claude
      Code's documentation. The adapter gives every agent a status line
      command that saves its input as `status-line.json` in the session's
      runtime folder, and the newest of those files is read here. Claude
      Code gives the figures only to a subscriber and only after the first
      reply of a session, and it leaves out a window that is not running.
      No limit for one model is in it.

    * Claude Code's own cache of the plan's usage (`usage_cache`), which is
      `cachedUsageUtilization` in its state file, `.claude.json`. It holds
      what the `/usage` screen shows, with the limits for one model
      (`limits`, such as the weekly limit for Fable), and when it was
      fetched. Nothing documents it, and Claude Code fills it only now and
      then, so a figure from it can be hours old. A shape that is not
      recognised gives nothing.

  Both are read as they are found: this module asks Anthropic nothing and
  never reads the account's credentials.
  """

  alias Joseph.Harness.ClaudeCode.Trust
  alias Joseph.Paths

  @harness "claude-code"

  # The file the status line command writes in a session's runtime folder.
  @status_file "status-line.json"

  # How many of the newest status line files are looked at for one that
  # has the limits in it.
  @newest 5

  @windows [
    {"five_hour", "five_hour", "5-hour", 300, nil},
    {"seven_day", "seven_day", "Weekly", 10_080, nil},
    {"seven_day_opus", "seven_day:opus", "Weekly · Opus", 10_080, "opus"},
    {"seven_day_sonnet", "seven_day:sonnet", "Weekly · Sonnet", 10_080, "sonnet"}
  ]

  @doc "The name of the file a session's status line command writes."
  def status_file, do: @status_file

  @doc """
  The shell command for Claude Code's `statusLine` setting. It saves what
  Claude Code passes it in `dir` and prints nothing, so no status line is
  drawn. The file is written under another name first, so a reader never
  finds half of one.
  """
  def status_line_command(dir) do
    file = Path.join(dir, @status_file)
    "t=#{quote_arg(file <> ".")}$$; cat > \"$t\" && mv -f \"$t\" #{quote_arg(file)}"
  end

  defp quote_arg(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  The readings each source has now, as a list of maps with `:readings`,
  `:observed_at` and `:replaces` for `Joseph.Usage.record/3`.

  Options: `:runtime` (the folder that holds the sessions' runtime
  folders) and `:config_file` (Claude Code's state file).
  """
  def collect(opts \\ []) do
    config = Application.get_env(:joseph, Joseph.Harness.ClaudeCode, [])
    runtime = Keyword.get_lazy(opts, :runtime, fn -> Paths.get(:runtime) end)

    config_file =
      Keyword.get_lazy(opts, :config_file, fn ->
        Keyword.get(config, :config_file, Trust.config_file())
      end)

    Enum.reject([read_status_lines(runtime), read_cache(config_file)], &is_nil/1)
  end

  @doc """
  The limits in the newest status line file under `runtime` that has any,
  or nil. The figure is as old as the file.
  """
  def read_status_lines(runtime) do
    runtime
    |> Path.join("*/" <> @status_file)
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} -> [{mtime, path}]
        _ -> []
      end
    end)
    |> Enum.sort(:desc)
    |> Enum.take(@newest)
    |> Enum.find_value(fn {mtime, path} ->
      observed_at = DateTime.from_unix!(mtime)

      with {:ok, text} <- File.read(path),
           {:ok, %{} = input} <- Jason.decode(text),
           {:ok, readings} <- status_line(input, observed_at) do
        %{readings: readings, observed_at: observed_at, replaces: []}
      else
        _ -> nil
      end
    end)
  end

  @doc """
  The limits in what Claude Code passed a status line command, taken at
  `observed_at`. `:none` when it has no `rate_limits`, which is so before
  the first reply of a session and for an account with no subscription.
  """
  def status_line(%{"rate_limits" => %{} = limits}, %DateTime{} = observed_at) do
    readings =
      for {name, key, label, minutes, model} <- @windows,
          %{"used_percentage" => used} = window <- [limits[name]],
          is_number(used) do
        %{
          key: key,
          label: label,
          model: model,
          window_minutes: minutes,
          used_percent: used / 1,
          resets_at: instant(window["resets_at"]),
          observed_at: observed_at,
          source: "status_line",
          plan: nil
        }
      end

    {:ok, readings}
  end

  def status_line(_input, _observed_at), do: :none

  @doc "The limits in Claude Code's usage cache in the state file at `path`, or nil."
  def read_cache(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = state} <- Jason.decode(text),
         {:ok, readings, observed_at} <- cache(state) do
      %{readings: readings, observed_at: observed_at, replaces: ["usage_cache"]}
    else
      _ -> nil
    end
  end

  @doc """
  The limits in the usage cache of a decoded state file, with when Claude
  Code fetched them. `:none` when there is no cache, when it is for
  another account than the one logged in, or when its shape is not the
  one known.
  """
  def cache(
        %{"cachedUsageUtilization" => %{"fetchedAtMs" => ms, "utilization" => %{} = usage}} =
          state
      )
      when is_integer(ms) do
    cached = state["cachedUsageUtilization"]
    account = state["oauthAccount"] || %{}

    with true <- same_account?(cached["accountUuid"], account["accountUuid"]),
         {:ok, observed_at} <- DateTime.from_unix(ms, :millisecond) do
      plan = if is_binary(account["planDisplayName"]), do: account["planDisplayName"]

      readings =
        (named_windows(usage) ++ listed_limits(usage))
        |> Map.new(&{&1.key, &1})
        |> Map.values()
        |> Enum.map(
          &Map.merge(&1, %{observed_at: observed_at, source: "usage_cache", plan: plan})
        )
        |> Enum.sort_by(& &1.key)

      {:ok, readings, observed_at}
    else
      _ -> :none
    end
  end

  def cache(_state), do: :none

  # Claude Code drops a cache that belongs to another account. A cache
  # that names no account is taken as it is.
  defp same_account?(nil, _account), do: true
  defp same_account?(cached, account), do: cached == account

  # The windows the cache names outright, each with `utilization`.
  defp named_windows(usage) do
    for {name, key, label, minutes, model} <- @windows,
        %{} = window <- [usage[name]],
        used = number(window["utilization_precise"]) || number(window["utilization"]) do
      %{
        key: key,
        label: label,
        model: model,
        window_minutes: minutes,
        used_percent: used,
        resets_at: instant(window["resets_at"])
      }
    end
  end

  # The list the `/usage` screen is drawn from. An entry has a `kind` and
  # a `group`, a `percent`, and a `scope` when it is for one model or one
  # surface.
  defp listed_limits(%{"limits" => limits}) when is_list(limits) do
    for %{} = limit <- limits,
        used = number(limit["percent_precise"]) || number(limit["percent"]),
        {key, label, minutes} <- [window(limit)] do
      {suffix, scope_label, model} = scope(limit["scope"])

      %{
        key: key <> suffix,
        label: label <> scope_label,
        model: model,
        window_minutes: minutes,
        used_percent: used,
        resets_at: instant(limit["resets_at"])
      }
    end
  end

  defp listed_limits(_usage), do: []

  defp window(limit) do
    kind = text(limit["kind"])
    group = text(limit["group"])

    cond do
      group == "weekly" or starts?(kind, "weekly") -> {"seven_day", "Weekly", 10_080}
      group == "session" or starts?(kind, "session") -> {"five_hour", "5-hour", 300}
      starts?(kind, "five_hour") -> {"five_hour", "5-hour", 300}
      name = kind || group -> {name, name |> String.replace("_", " ") |> String.capitalize(), nil}
      true -> nil
    end
  end

  defp scope(%{"model" => %{"display_name" => name}}) when is_binary(name) and name != "",
    do: {":" <> slug(name), " · " <> name, slug(name)}

  defp scope(%{"surface" => %{"display_name" => name}}) when is_binary(name) and name != "",
    do: {":surface-" <> slug(name), " · " <> name, nil}

  defp scope(_scope), do: {"", "", nil}

  defp slug(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9.]+/, "-") |> String.trim("-")
  end

  defp starts?(nil, _prefix), do: false
  defp starts?(text, prefix), do: String.starts_with?(text, prefix)

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp number(value) when is_number(value), do: value / 1
  defp number(_value), do: nil

  # The status line gives Unix seconds and the cache an ISO 8601 time.
  defp instant(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp instant(seconds) when is_float(seconds), do: instant(round(seconds))

  defp instant(text) when is_binary(text) do
    # The cache gives a reset such as 01:59:59.942876, which is meant as
    # 02:00, so it is rounded to the nearest second.
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        at |> DateTime.add(500_000, :microsecond) |> DateTime.truncate(:second)

      _ ->
        nil
    end
  end

  defp instant(_other), do: nil

  @doc "The harness these figures are for."
  def harness, do: @harness
end
