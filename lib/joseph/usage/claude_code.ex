defmodule Joseph.Usage.ClaudeCode do
  @moduledoc """
  What Claude Code says about the Claude subscription's limits.

  There are two sources, and neither costs anything to read. Each gives
  `{:ok, answer}` for `Joseph.Usage.record/3`, `:none` when it has nothing
  to say yet, or `{:error, kind}`. An answer with any part that cannot be
  read is refused whole, so a change of shape gives an error and never a
  figure put in the wrong place.

    * The status line (`status_line`). Claude Code passes `rate_limits` to
      a status line command: `five_hour` and `seven_day`, each with
      `used_percentage` and `resets_at` in Unix seconds. This is in Claude
      Code's documentation. The adapter gives every agent a status line
      command (`status_line_command/2`) that takes the top-level
      `rate_limits` out of its input with `jq`, saves it alone as
      `status-line.json` in the session's runtime folder, readable by the
      server's user alone, and prints nothing. It writes the file only
      when the figures differ from the ones in it, so the file's time is
      when they were new, since Claude Code runs the command again with
      the same figures whenever its screen changes. The newest file is
      read here. When `jq` fails, the command removes its file and leaves
      `status-line.error`, which makes the source fail here; with no `jq`
      on the server, agents get no command and the source fails too.
      Claude Code gives the figures only to a subscriber and only after
      the first reply of a session, and it leaves out a window that is not
      running. No limit for one model is in it.

    * Claude Code's own cache of the plan's usage (`usage_cache`), which is
      `cachedUsageUtilization` in its state file, `.claude.json`. It holds
      what the `/usage` screen shows, with the limits for one model
      (`limits`, such as the weekly limit for Fable), and when it was
      fetched. Nothing documents it, and Claude Code fills it only now and
      then, so a figure from it can be hours old.

  This module asks Anthropic nothing. Of the state file, which can hold a
  managed API key, the configuration of MCP servers and the account's
  email, it takes only `cachedUsageUtilization` and the account's ID and
  plan name (`Joseph.Usage.JsonScan`), and gives nothing when the file is
  not well-formed JSON. Nothing read is logged.
  """

  alias Joseph.Harness.ClaudeCode.Trust
  alias Joseph.Paths
  alias Joseph.Usage
  alias Joseph.Usage.JsonScan

  @harness "claude-code"

  # The files the status line command writes in a session's runtime folder.
  @status_file "status-line.json"
  @error_file "status-line.error"

  # The windows Claude Code names outright, in the status line and in the
  # cache: its name, the key and label here, the length and the model.
  @windows [
    {"five_hour", "five_hour", "5-hour", 300, nil},
    {"seven_day", "seven_day", "Weekly", 10_080, nil},
    {"seven_day_opus", "seven_day:opus", "Weekly · Opus", 10_080, "opus"},
    {"seven_day_sonnet", "seven_day:sonnet", "Weekly · Sonnet", 10_080, "sonnet"}
  ]

  @cache_paths [
    ["cachedUsageUtilization"],
    ["oauthAccount", "accountUuid"],
    ["oauthAccount", "planDisplayName"]
  ]

  @doc "The name of the file a session's status line command writes."
  def status_file, do: @status_file

  @doc "The name of the file the command leaves when it could not read its input."
  def error_file, do: @error_file

  @doc """
  The `jq` the status line command runs: `config :joseph, :usage, jq:`, or
  the one on the server's `PATH`. Nil when there is none.
  """
  def jq do
    case :joseph |> Application.get_env(:usage, []) |> Keyword.fetch(:jq) do
      {:ok, path} -> path
      :error -> System.find_executable("jq")
    end
  end

  # The top-level rate_limits of Claude Code's input, when it is an
  # object with something in it.
  @filter ~S'if (.rate_limits | type) == "object" and (.rate_limits | length) > 0 then {rate_limits} else empty end'

  @doc """
  The shell command for Claude Code's `statusLine` setting, or nil when
  there is no `jq`. It saves the top-level `rate_limits` of what Claude
  Code passes it in `dir` as `{"rate_limits":...}`, mode 0600 whatever
  was there before, and prints nothing, so no status line is drawn. The
  rest of the input, such as the session's ID, folder and transcript, is
  not saved.

  The file is written only when the figures differ from the ones in it,
  so its time is when they changed, and under another name first, so a
  reader never finds half of one. When `jq` cannot read the input, or is
  gone, the file is removed and the error file written in its place.
  """
  def status_line_command(dir, jq \\ jq())
  def status_line_command(_dir, nil), do: nil

  def status_line_command(dir, jq) do
    file = quote_arg(Path.join(dir, @status_file))
    error = quote_arg(Path.join(dir, @error_file))

    "umask 077; f=#{file}; e=#{error}; " <>
      "r=$(#{quote_arg(jq)} -c #{quote_arg(@filter)} 2>/dev/null) || " <>
      "{ rm -f \"$f\"; echo jq > \"$e\"; exit 0; }; " <>
      "[ -n \"$r\" ] || exit 0; " <>
      "rm -f \"$e\"; " <>
      "if [ \"$r\" = \"$(cat \"$f\" 2>/dev/null)\" ]; then chmod 600 \"$f\"; exit 0; fi; " <>
      "t=\"$f.$$\"; printf '%s\\n' \"$r\" > \"$t\" && chmod 600 \"$t\" && mv -f \"$t\" \"$f\""
  end

  defp quote_arg(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  What each source has now, as `{source, result}` pairs.

  Options: `:runtime` (the folder that holds the sessions' runtime
  folders), `:config_file` (Claude Code's state file) and `:jq`.
  """
  def collect(opts \\ []) do
    config = Application.get_env(:joseph, Joseph.Harness.ClaudeCode, [])
    runtime = Keyword.get_lazy(opts, :runtime, fn -> Paths.get(:runtime) end)

    config_file =
      Keyword.get_lazy(opts, :config_file, fn ->
        Keyword.get(config, :config_file, Trust.config_file())
      end)

    status =
      if Keyword.get_lazy(opts, :jq, &jq/0),
        do:
          Usage.safely("reading Claude Code's status line", fn -> read_status_lines(runtime) end),
        else: {:error, :jq_not_found}

    [
      {"status_line", status},
      {"usage_cache",
       Usage.safely("reading Claude Code's usage cache", fn -> read_cache(config_file) end)}
    ]
  end

  @doc """
  The answer in the newest status line file under `runtime` that has
  figures, with the file's time. Files with no figures are passed over,
  however many there are. An error when the newest file with something in
  it cannot be read as an answer, or when a command has failed since the
  newest file was written.
  """
  def read_status_lines(runtime) do
    newest = newest(runtime, @status_file)
    failed = newest(runtime, @error_file)

    if failed != [] and (newest == [] or elem(hd(failed), 0) >= elem(hd(newest), 0)),
      do: {:error, :status_command_failed},
      else: first_readable(newest)
  end

  defp newest(runtime, name) do
    runtime
    |> Path.join("*/" <> name)
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} -> [{mtime, path}]
        _gone -> []
      end
    end)
    |> Enum.sort(:desc)
  end

  # The newest file that is still there. Its time is taken from the file
  # as it was opened, so that the time and the contents belong together.
  defp first_readable([]), do: :none

  defp first_readable([{_mtime, path} | older]) do
    with {:ok, text, mtime} <- read_with_time(path),
         {:ok, input} <- decode(text),
         {:ok, observed_at} <- DateTime.from_unix(mtime),
         :none <- status_line(input, observed_at) do
      first_readable(older)
    else
      :gone -> first_readable(older)
      {:error, :invalid_unix_time} -> {:error, :unexpected_shape}
      result -> result
    end
  end

  defp read_with_time(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          with {:ok, info} <- :file.read_file_info(file, [{:time, :posix}]),
               {:ok, text} <- read_all(file, []) do
            {:ok, text, File.Stat.from_record(info).mtime}
          else
            _ -> :gone
          end
        after
          :file.close(file)
        end

      {:error, _reason} ->
        :gone
    end
  end

  defp read_all(file, parts) do
    case :file.read(file, 65_536) do
      {:ok, data} -> read_all(file, [parts, data])
      :eof -> {:ok, IO.iodata_to_binary(parts)}
      error -> error
    end
  end

  @doc """
  The answer in what Claude Code passed a status line command, taken at
  `observed_at`. `:none` when it has no `rate_limits`, or an empty one,
  which is so before the first reply of a session and for an account with
  no subscription, and an error when `rate_limits` has a window that
  cannot be read or none that is known.
  """
  def status_line(%{} = input, %DateTime{} = observed_at) do
    case input["rate_limits"] do
      limits when limits in [nil, %{}] ->
        :none

      %{} = limits ->
        with {:ok, readings} <- named_windows(limits, "used_percentage", &unix/1),
             [_ | _] <- readings do
          {:ok, %{observed_at: observed_at, readings: readings}}
        else
          _ -> {:error, :unexpected_shape}
        end

      _other ->
        {:error, :unexpected_shape}
    end
  end

  def status_line(_input, _observed_at), do: {:error, :unexpected_shape}

  # The windows a map names outright. A window that is null is not
  # running; one that is there must have a figure that can be read.
  defp named_windows(limits, field, time) do
    all(@windows, fn {name, key, label, minutes, model} ->
      case limits[name] do
        nil ->
          {:ok, []}

        %{} = window ->
          used = number(window[field <> "_precise"]) || number(window[field])

          with true <- used != nil,
               {:ok, resets_at} <- time.(window["resets_at"]) do
            {:ok,
             [
               %{
                 key: key,
                 label: label,
                 model: model,
                 window_minutes: minutes,
                 used_percent: used,
                 resets_at: resets_at
               }
             ]}
          else
            _ -> :error
          end

        _other ->
          :error
      end
    end)
  end

  @doc """
  The answer in Claude Code's usage cache in the state file at `path`.
  `:none` when there is no file or no cache, or when the cache is for
  another account than the one logged in; an error when the file is not
  well-formed JSON or the cache has a part that cannot be read.
  """
  def read_cache(path) do
    case JsonScan.values(path, @cache_paths) do
      {:ok, found} ->
        with {:ok, cached} <- decode(found[["cachedUsageUtilization"]]),
             {:ok, account} <- decode(found[["oauthAccount", "accountUuid"]]),
             {:ok, plan} <- decode(found[["oauthAccount", "planDisplayName"]]) do
          cache(cached, account, plan)
        end

      :error ->
        {:error, :not_json}

      {:error, :enoent} ->
        :none

      {:error, _reason} ->
        {:error, :unreadable}
    end
  end

  defp decode(nil), do: {:ok, nil}

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :not_json}
    end
  end

  @doc """
  The answer in a decoded usage cache, with the account and plan name of
  the account that is logged in.
  """
  def cache(cached, account, plan)

  def cache(nil, _account, _plan), do: :none

  def cache(%{"fetchedAtMs" => ms, "utilization" => %{} = usage} = cached, account, plan)
      when is_integer(ms) do
    owner = cached["accountUuid"]

    with true <- text_or_nil?(account) and text_or_nil?(plan) and text_or_nil?(owner),
         {:ok, observed_at} <- DateTime.from_unix(ms, :millisecond),
         {:ok, named} <- named_windows(usage, "utilization", &iso/1),
         {:ok, listed} <- listed_limits(usage["limits"]) do
      # Claude Code drops a cache that belongs to another account.
      if is_binary(owner) and is_binary(account) and owner != account do
        :none
      else
        listed_keys = MapSet.new(listed, & &1.key)
        readings = Enum.reject(named, &(&1.key in listed_keys)) ++ listed

        {:ok,
         %{
           observed_at: observed_at,
           readings: Enum.sort_by(readings, & &1.key),
           account: account || owner,
           plan: plan
         }}
      end
    else
      _ -> {:error, :unexpected_shape}
    end
  end

  def cache(_cached, _account, _plan), do: {:error, :unexpected_shape}

  # The list the `/usage` screen is drawn from. An entry has a `kind` and
  # a `group`, a `percent`, and a `scope` when it is for one model or one
  # surface. An entry whose window is not one known here is passed over,
  # since it cannot be put in the wrong place. One that is known must be
  # read whole: a scoped kind with no scope, or a scope that is not
  # understood, refuses the cache rather than give one model's figure the
  # whole plan's key. Two entries for one key refuse it too.
  defp listed_limits(nil), do: {:ok, []}

  defp listed_limits(limits) when is_list(limits) do
    with {:ok, readings} <- all(limits, &listed/1) do
      keys = Enum.map(readings, & &1.key)
      if Enum.uniq(keys) == keys, do: {:ok, readings}, else: :error
    end
  end

  defp listed_limits(_limits), do: :error

  defp listed(%{} = limit) do
    kind = limit["kind"]
    group = limit["group"]

    with true <- text_or_nil?(kind) and text_or_nil?(group),
         {key, label, minutes} <- window(kind, group),
         used when used != nil <- number(limit["percent_precise"]) || number(limit["percent"]),
         {:ok, resets_at} <- iso(limit["resets_at"]),
         {:ok, {suffix, scope_label, model}} <- scope(limit["scope"], kind) do
      {:ok,
       [
         %{
           key: key <> suffix,
           label: label <> scope_label,
           model: model,
           window_minutes: minutes,
           used_percent: used,
           resets_at: resets_at
         }
       ]}
    else
      :unknown -> {:ok, []}
      _ -> :error
    end
  end

  defp listed(_limit), do: :error

  defp window(kind, group) do
    cond do
      group == "weekly" or starts?(kind, "weekly") -> {"seven_day", "Weekly", 10_080}
      group == "session" or starts?(kind, "session") -> {"five_hour", "5-hour", 300}
      starts?(kind, "five_hour") -> {"five_hour", "5-hour", 300}
      true -> :unknown
    end
  end

  # The whole plan has no scope, or one with nothing in it, unless its
  # kind says it is scoped.
  defp scope(scope, kind) do
    scoped? = is_binary(kind) and String.contains?(kind, "scoped")

    cond do
      empty_scope?(scope) and scoped? -> :error
      empty_scope?(scope) -> {:ok, {"", "", nil}}
      not is_map(scope) -> :error
      name = named(scope["model"]) -> {:ok, {":" <> slug(name), " · " <> name, slug(name)}}
      name = named(scope["surface"]) -> {:ok, {":surface-" <> slug(name), " · " <> name, nil}}
      true -> :error
    end
  end

  defp empty_scope?(nil), do: true
  defp empty_scope?(%{} = scope), do: Enum.all?(Map.values(scope), &is_nil/1)
  defp empty_scope?(_scope), do: false

  defp named(%{"display_name" => name}) when is_binary(name) and name != "", do: name
  defp named(_part), do: nil

  defp slug(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9.]+/, "-") |> String.trim("-")
  end

  # Applies `fun`, which gives `{:ok, list}` or an error, to each item,
  # and gives every list joined, or the first error.
  defp all(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, list} -> {:cont, {:ok, acc ++ list}}
        _error -> {:halt, :error}
      end
    end)
  end

  defp starts?(nil, _prefix), do: false
  defp starts?(text, prefix), do: String.starts_with?(text, prefix)

  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)

  defp number(value) when is_number(value) and value >= 0, do: value / 1
  defp number(_value), do: nil

  # The status line gives Unix seconds and the cache an ISO 8601 time; a
  # window with no reset gives null.
  defp unix(nil), do: {:ok, nil}

  defp unix(seconds) when is_number(seconds) do
    case DateTime.from_unix(round(seconds)) do
      {:ok, at} -> {:ok, at}
      _ -> :error
    end
  end

  defp unix(_other), do: :error

  defp iso(nil), do: {:ok, nil}

  defp iso(text) when is_binary(text) do
    # The cache gives a reset such as 01:59:59.942876, which is meant as
    # 02:00, so it is rounded to the nearest second.
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        {:ok, at |> DateTime.add(500_000, :microsecond) |> DateTime.truncate(:second)}

      _ ->
        :error
    end
  end

  defp iso(_other), do: :error

  @doc "The harness these figures are for."
  def harness, do: @harness
end
