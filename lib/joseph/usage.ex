defmodule Joseph.Usage do
  @moduledoc """
  How much of each plan's allowance is used: the Claude subscription
  behind `claude-code`, the ChatGPT plan behind `codex` and the GitHub
  Copilot plan behind `copilot`.

  Each window comes from exactly one source, and nothing is blended:

    * `claude-code` `five_hour` and `seven_day`: Claude Code's status line
      input (`Joseph.Usage.ClaudeCode`).
    * `claude-code` `model:<name>:<minutes>`, a model's own limit:
      Anthropic's OAuth usage endpoint (`Joseph.Usage.ClaudeApi`), asked
      every 15 minutes at most.
    * `codex` `five_hour` and `seven_day`: Codex's app server
      (`Joseph.Usage.Codex`).
    * `copilot` `monthly`, the plan's monthly AI credits: Copilot CLI's
      headless server (`Joseph.Usage.Copilot`).

  A source hands `record/1` a reading. A reading taken no later than the
  window's current one is ignored; a newer one replaces it and is kept in
  `usage_samples` as well when its figures changed or the last sample is
  five minutes old. Samples are pruned after `@keep_days` days. A harness
  has one account: when a source reports another account or plan, the
  harness's windows are cleared, its generation goes up and it starts
  afresh. Each sample carries the account and generation it was taken
  under, so a series never runs across two accounts.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Usage.{Harness, Sample, Window}

  @topic "usage"
  @keep_days 30
  # A reading whose figures have not changed is kept as a sample when the
  # last one is this many seconds old.
  @sample_every 300

  @harness_names %{
    "claude-code" => "Claude Code",
    "codex" => "Codex",
    "copilot" => "GitHub Copilot"
  }

  # How often the sources are read, all in milliseconds. `config :joseph,
  # :usage` overrides them; the floors cannot be set below `@min_floor`.
  @defaults [
    interval: :timer.minutes(1),
    claude_api_every: :timer.minutes(30),
    claude_api_floor: :timer.minutes(15),
    codex_every: :timer.minutes(30),
    codex_floor: :timer.minutes(10),
    copilot_every: :timer.minutes(30),
    copilot_floor: :timer.minutes(10),
    active_within: :timer.minutes(45),
    app_server_idle: :timer.minutes(10),
    refresh_wait: :timer.seconds(20)
  ]
  @min_floor %{
    claude_api_floor: :timer.minutes(15),
    codex_floor: :timer.minutes(5),
    copilot_floor: :timer.minutes(5)
  }

  # The remote source of each harness, which is only asked when there is
  # a reason to.
  @remote %{"claude-code" => "usage_api", "codex" => "app_server", "copilot" => "quota_api"}

  # The kinds of turn failure that mean a plan's limit was hit: Claude
  # Code's `rate_limit` and Codex's `usage_limit_exceeded`, which the
  # Copilot adapter also uses for its limits.
  @limit_errors ~w(rate_limit rate_limited usage_limit_exceeded)

  def topic, do: @topic

  @doc "Whether usage is collected: `config :joseph, :usage, enabled:`."
  def enabled?, do: :joseph |> Application.get_env(:usage, []) |> Keyword.get(:enabled, true)

  @doc """
  A timing setting, in milliseconds, from `config :joseph, :usage` or the
  default. A floor is never below its minimum, and an interval between
  polls never below its floor. `overrides` (a keyword list, such as the
  collector's start options) comes before the configuration.
  """
  def setting(key, overrides \\ []) do
    config = Application.get_env(:joseph, :usage, [])
    value = Keyword.get_lazy(overrides, key, fn -> Keyword.get(config, key, @defaults[key]) end)

    case key do
      :claude_api_every -> max(value, setting(:claude_api_floor, overrides))
      :codex_every -> max(value, setting(:codex_floor, overrides))
      :copilot_every -> max(value, setting(:copilot_floor, overrides))
      floor when is_map_key(@min_floor, floor) -> max(value, @min_floor[floor])
      _ -> value
    end
  end

  @doc "The remote source of `harness`, or nil when it has none."
  def remote_source(harness), do: Map.get(@remote, harness)

  @doc """
  When a session of `harness` was last active: now, while one is starting
  or in a turn, and otherwise the last change to any session of the
  harness that has started and is not archived. Nil when there is none.
  """
  def last_active(harness, now \\ DateTime.utc_now()) do
    sessions =
      from s in Joseph.Sessions.Session,
        where: s.harness == ^harness and not is_nil(s.started_at) and s.status != "archived"

    if Repo.exists?(where(sessions, [s], s.status in ["starting", "running"])),
      do: now,
      else: Repo.one(select(sessions, [s], max(s.updated_at)))
  end

  @doc "Whether a session of `harness` was active within `active_within`."
  def active?(harness, now \\ DateTime.utc_now(), within \\ nil) do
    within = within || setting(:active_within)

    case last_active(harness, now) do
      %DateTime{} = at -> DateTime.diff(now, at, :millisecond) <= within
      nil -> false
    end
  end

  @doc """
  Asks the collector to read the remote sources of `harnesses` (all by
  default) now, if their floors allow; within a floor nothing is asked
  and the stored figures stand. With `wait: true` it waits until the
  reads are done, or `refresh_wait` has passed, and returns `:ok`;
  otherwise it returns at once. Does nothing when the collector is not
  running.
  """
  def refresh(harnesses \\ :all, opts \\ []) do
    server = Keyword.get(opts, :server, Joseph.Usage.Collector)

    if Keyword.get(opts, :wait, false) do
      try do
        GenServer.call(server, {:refresh, harnesses, true}, setting(:refresh_wait) + 5_000)
      catch
        :exit, _reason -> :ok
      end
    else
      GenServer.cast(server, {:refresh, harnesses, false})
    end
  end

  @doc """
  Called when a turn of a `harness` session failed with the kind of error
  `error`: one that means a limit was hit asks for that harness's figures
  again, within the floor. Returns whether it asked.
  """
  def turn_failed(harness, error, opts \\ []) do
    if enabled?() and error in @limit_errors and Map.has_key?(@remote, harness) do
      refresh([harness], opts)
      true
    else
      false
    end
  end

  @doc """
  Whether `error`, a harness's name for the kind of error a turn ended
  in, means a plan's limit was hit. An error about billing, signing in or
  the model is not one.
  """
  def limit_error?(error), do: error in @limit_errors

  @doc """
  When the allowance of `harness` that is used up comes back: the latest
  reset among its windows that stand at 100 % and have not reset by
  `now`. One model's window counts only for a session that runs that
  model, or that leaves the model to the harness. Nil when no window is
  known to be full.
  """
  def full_until(harness, model, now \\ DateTime.utc_now()) do
    model = model && String.downcase(model)

    Repo.all(
      from w in Window,
        where: w.harness == ^harness and w.percent >= 100.0 and w.resets_at > ^now,
        select: {w.model, w.resets_at}
    )
    |> Enum.filter(fn {of, _resets_at} ->
      of == nil or model == nil or String.contains?(model, String.downcase(of))
    end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc """
  Records a reading: a map with `:harness`, `:source`, `:observed_at` and
  `:windows` (each with `:window`, `:label`, `:model`, `:minutes`,
  `:percent` and `:resets_at`), and optionally `:account` and `:plan`
  (which identify the account; nil means the source does not say),
  `:account_since` (the earliest time that account can have been in use,
  such as when the credentials file was written) and `:allowed`. Clears
  the source's error.

  A reading with the same figures as the window's current one only moves
  its time on; it is kept as a sample when the last sample of the window
  is `@sample_every` old.
  """
  def record(%{harness: harness, source: source, observed_at: observed_at} = reading) do
    observed_at = usec(observed_at)

    {:ok, changed?} =
      Repo.transaction(fn ->
        row = harness_row(harness)
        {row, reset?} = check_account(row, reading)

        # A reading from before the account changed is about the old one,
        # unless it is the one that named the new account.
        fresh? =
          reset? or row.changed_at == nil or
            DateTime.compare(observed_at, row.changed_at) != :lt

        written =
          if fresh?,
            do: Enum.count(reading.windows, &write_window(row, source, observed_at, &1)),
            else: 0

        errors = Map.delete(row.errors || %{}, source)
        allowed = Map.get(reading, :allowed, row.allowed)

        row
        |> Ecto.Changeset.change(errors: errors, allowed: allowed)
        |> Repo.insert_or_update!()

        reset? or written > 0 or errors != row.errors or allowed != row.allowed
      end)

    if changed?, do: broadcast()
    :ok
  end

  @doc "Records that `source` of `harness` could not be read, with the kind of error."
  def record_error(harness, source, kind) do
    row = harness_row(harness)
    error = %{"kind" => to_string(kind), "at" => DateTime.to_iso8601(DateTime.utc_now())}

    if get_in(row.errors, [source, "kind"]) != error["kind"] do
      row
      |> Ecto.Changeset.change(errors: Map.put(row.errors || %{}, source, error))
      |> Repo.insert_or_update!()

      broadcast()
    end

    :ok
  end

  defp usec(%DateTime{microsecond: {us, _precision}} = at), do: %{at | microsecond: {us, 6}}

  defp harness_row(harness), do: Repo.get(Harness, harness) || %Harness{harness: harness}

  # The account and plan, where the reading names them. A change from a
  # known one clears the harness's windows and its errors.
  #
  # The change is dated from when the new account can first have been in
  # use (`:account_since`), not from when it was noticed, so that a status
  # line the new account wrote in between, which names no account, is
  # still taken. Each change starts a new generation of samples.
  defp check_account(row, %{account: account} = reading) when is_binary(account) do
    plan = reading[:plan]
    changed? = row.account != nil and (row.account != account or row.plan != plan)

    changes =
      if changed? do
        Repo.delete_all(from w in Window, where: w.harness == ^row.harness)
        now = DateTime.utc_now()

        since =
          case reading[:account_since] do
            %DateTime{} = at -> Enum.min([usec(at), now], DateTime)
            _ -> now
          end

        %{
          account: account,
          plan: plan,
          changed_at: since,
          generation: (row.generation || 0) + 1,
          allowed: nil,
          errors: %{}
        }
      else
        %{account: account, plan: plan}
      end

    {row |> Ecto.Changeset.change(changes) |> Repo.insert_or_update!(), changed?}
  end

  defp check_account(row, _reading), do: {row, false}

  # Writes a window's reading when it is newer than the current one, and
  # keeps it as a sample when its figures changed or the last sample is
  # old enough. True when it was written.
  defp write_window(row, source, observed_at, reading) do
    harness = row.harness
    current = Repo.get_by(Window, harness: harness, window: reading.window)

    if current && current.observed_at &&
         DateTime.compare(observed_at, current.observed_at) != :gt do
      false
    else
      fields = %{
        label: reading.label,
        model: reading[:model],
        minutes: reading[:minutes],
        percent: reading.percent / 1,
        resets_at: reading.resets_at,
        observed_at: observed_at,
        source: source
      }

      same? =
        current != nil and current.percent == fields.percent and
          current.resets_at == fields.resets_at

      (current || %Window{harness: harness, window: reading.window})
      |> Ecto.Changeset.change(fields)
      |> Repo.insert_or_update!()

      generation = row.generation || 0

      if not same? or sample_due?(harness, reading.window, generation, observed_at) do
        Repo.insert!(%Sample{
          harness: harness,
          window: reading.window,
          model: reading[:model],
          percent: fields.percent,
          resets_at: reading.resets_at,
          observed_at: observed_at,
          source: source,
          account: row.account,
          generation: generation
        })
      end

      true
    end
  end

  defp sample_due?(harness, window, generation, observed_at) do
    last =
      Repo.one(
        from s in Sample,
          where: s.harness == ^harness and s.window == ^window and s.generation == ^generation,
          select: max(s.observed_at)
      )

    last == nil or DateTime.diff(observed_at, last) >= @sample_every
  end

  @doc """
  When `source` of `harness` may next be asked, or nil when it may be
  asked now. The collector keeps this in the database so that a restart
  keeps to it.
  """
  def not_before(harness, source) do
    with %Harness{not_before: %{} = times} <- Repo.get(Harness, harness),
         text when is_binary(text) <- times[source],
         {:ok, at, _offset} <- DateTime.from_iso8601(text) do
      at
    else
      _ -> nil
    end
  end

  @doc "When `source` of `harness` was last asked, or nil."
  def polled_at(harness, source) do
    with %Harness{polled_at: %{} = times} <- Repo.get(Harness, harness),
         text when is_binary(text) <- times[source],
         {:ok, at, _offset} <- DateTime.from_iso8601(text) do
      at
    else
      _ -> nil
    end
  end

  @doc """
  Records that `source` of `harness` is being asked at `at`, and is not to
  be asked again before `not_before`, in one write.
  """
  def put_polled(harness, source, %DateTime{} = at, %DateTime{} = not_before) do
    row = harness_row(harness)

    row
    |> Ecto.Changeset.change(
      polled_at: Map.put(row.polled_at || %{}, source, DateTime.to_iso8601(at)),
      not_before: Map.put(row.not_before || %{}, source, DateTime.to_iso8601(not_before))
    )
    |> Repo.insert_or_update!()

    :ok
  end

  @doc "Records that `source` of `harness` is not to be asked before `at`."
  def put_not_before(harness, source, %DateTime{} = at) do
    row = harness_row(harness)

    row
    |> Ecto.Changeset.change(
      not_before: Map.put(row.not_before || %{}, source, DateTime.to_iso8601(at))
    )
    |> Repo.insert_or_update!()

    :ok
  end

  @doc "Deletes samples older than the days kept. Returns how many."
  def prune(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@keep_days * 86_400)
    {count, _} = Repo.delete_all(from s in Sample, where: s.observed_at < ^cutoff)
    count
  end

  @doc """
  What there is to show, a map for each harness with readings or errors:
  `:harness`, `:name`, `:plan`, `:annotations` (for the harness as a
  whole) and `:windows`, each with `:window`, `:label`, `:model`,
  `:percent`, `:resets_at`, `:observed_at`, `:minutes`, `:source`,
  `:state`, `:stale` (its source failed since, so it is the last figure
  known) and `:idle` (no session of the harness has been active within
  `active_within`, so it is not being read again). Each harness also has
  `:active` and `:last_active_at` (`last_active/2`).

  A window whose reset has passed has the state `reset` and no percent,
  since nothing is known of the new one. An annotation is a map with
  `:kind` (`not_allowed`, `no_jq`, `paused`, `signed_out`, `not_signed_in`
  or `error`) and `:message`.
  """
  def current(now \\ DateTime.utc_now()) do
    windows =
      Repo.all(from w in Window, order_by: [w.harness, w.window]) |> Enum.group_by(& &1.harness)

    harnesses = Repo.all(Harness) |> Map.new(&{&1.harness, &1})
    no_jq? = no_jq?()
    within = setting(:active_within)

    (Map.keys(harnesses) ++ Map.keys(windows) ++ if(no_jq?, do: ["claude-code"], else: []))
    |> Enum.uniq()
    |> Enum.sort_by(&{Map.has_key?(@harness_names, &1) |> Kernel.not(), &1})
    |> Enum.map(fn name ->
      row = harnesses[name] || %Harness{harness: name}
      last_active = last_active(name, now)

      active? =
        last_active != nil and DateTime.diff(now, last_active, :millisecond) <= within

      %{
        harness: name,
        name: Map.get(@harness_names, name, name),
        plan: row.plan,
        active: active?,
        last_active_at: last_active,
        annotations: annotations(row, no_jq?),
        windows:
          windows
          |> Map.get(name, [])
          |> Enum.sort_by(&order/1)
          |> Enum.map(&window_view(&1, row, active?, now))
      }
    end)
  end

  defp order(%Window{window: "five_hour"}), do: {0, ""}
  defp order(%Window{window: "seven_day"}), do: {1, ""}
  defp order(%Window{window: window}), do: {2, window}

  # A figure whose source failed since is stale: it is the last one known.
  # One that has not failed but is not being read again, because no
  # session of the harness has been active lately, is idle.
  defp window_view(window, row, active?, now) do
    stale = Map.has_key?(row.errors || %{}, window.source)

    state =
      if window.resets_at && DateTime.compare(window.resets_at, now) != :gt,
        do: :reset,
        else: :current

    %{
      window: window.window,
      label: window.label,
      model: window.model,
      minutes: window.minutes,
      percent: if(state == :current, do: window.percent),
      resets_at: window.resets_at,
      observed_at: window.observed_at,
      source: window.source,
      state: state,
      stale: stale,
      idle: not active? and not stale
    }
  end

  # Claude Code's agents get no status line command without jq, so the
  # five-hour and weekly figures never come.
  defp no_jq?, do: enabled?() and Joseph.Usage.ClaudeCode.jq() == nil

  defp annotations(row, no_jq?) do
    not_allowed =
      if row.allowed == false,
        do: [%{kind: :not_allowed, message: not_allowed(row.harness)}],
        else: []

    jq =
      if no_jq? and row.harness == "claude-code",
        do: [
          %{
            kind: :no_jq,
            message:
              "jq is not on the server's PATH, so Claude Code's five-hour and weekly figures " <>
                "cannot be saved. Install jq and start the agents again."
          }
        ],
        else: []

    errors =
      for {source, %{"kind" => kind}} <- Enum.sort(row.errors || %{}),
          do: error(source, kind)

    not_allowed ++ jq ++ errors
  end

  defp not_allowed("copilot"),
    do:
      "GitHub Copilot's monthly allowance is spent and the plan allows no more use until it resets"

  defp not_allowed(_harness), do: "Codex says this account may not use its plan now"

  defp error("quota_api", "not_signed_in"),
    do: %{
      kind: :not_signed_in,
      message: "Copilot is not signed in, so its allowance is not checked."
    }

  defp error("quota_api", "no_command"),
    do: %{
      kind: :error,
      message: "The copilot command was not found, so its allowance is not checked."
    }

  defp error("usage_api", "token_expired"),
    do: %{
      kind: :paused,
      message:
        "Limits paused: Claude Code's access token has lapsed. Claude Code renews it when it next runs."
    }

  defp error("usage_api", "not_signed_in"),
    do: %{
      kind: :not_signed_in,
      message: "Not signed in with Claude, so the model limits are not checked."
    }

  defp error("usage_api", kind) when kind in ["sign_in_expired", "sign_in_refused"],
    do: %{
      kind: :signed_out,
      message: "Sign-in expired: run claude auth login as the server's user to sign in again."
    }

  defp error("usage_api", "rate_limited"),
    do: %{
      kind: :error,
      message:
        "Anthropic is turning usage checks away for now; the model limits are the last known."
    }

  defp error(source, kind),
    do: %{kind: :error, message: "#{source_name(source)} could not be read (#{kind})"}

  @doc "What `get_usage` gives: the windows of `current/1` as flat rows, and each harness's annotations."
  def for_agent(now \\ DateTime.utc_now()) do
    harnesses = current(now)

    %{
      rows:
        for h <- harnesses, w <- h.windows do
          w
          |> Map.take([
            :window,
            :label,
            :model,
            :percent,
            :resets_at,
            :observed_at,
            :source,
            :state,
            :stale,
            :idle
          ])
          |> Map.merge(%{
            harness: h.harness,
            age_minutes: w.observed_at && div(DateTime.diff(now, w.observed_at), 60)
          })
        end,
      harnesses:
        Enum.map(
          harnesses,
          &Map.take(&1, [:harness, :plan, :active, :last_active_at, :annotations])
        )
    }
  end

  @doc "A source's name as the page says it."
  def source_name("status_line"), do: "Claude Code's status line"
  def source_name("usage_api"), do: "Anthropic's usage endpoint"
  def source_name("app_server"), do: "Codex's app server"
  def source_name("quota_api"), do: "Copilot's headless server"
  def source_name(source), do: source

  @doc "Subscribes the caller to `:usage_changed`."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  defp broadcast, do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, :usage_changed)
end
