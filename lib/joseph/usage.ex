defmodule Joseph.Usage do
  @moduledoc """
  How much of each plan's allowance is used: the Claude subscription
  behind `claude-code` and the ChatGPT plan behind `codex`.

  Each window comes from exactly one source, and nothing is blended:

    * `claude-code` `five_hour` and `seven_day`: Claude Code's status line
      input (`Joseph.Usage.ClaudeCode`).
    * `claude-code` `model:<name>`, a model's own weekly limit:
      Anthropic's OAuth usage endpoint (`Joseph.Usage.ClaudeApi`), asked
      every 15 minutes at most.
    * `codex` `five_hour` and `seven_day`: Codex's app server
      (`Joseph.Usage.Codex`).

  A source hands `record/1` a reading. A reading taken no later than the
  window's current one is ignored; a newer one replaces it and is kept in
  `usage_samples` as well, which is pruned after `@keep_days` days. A
  harness has one account: when a source reports another account or plan,
  the harness's windows are cleared and it starts afresh.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Usage.{Harness, Sample, Window}

  @topic "usage"
  @keep_days 30

  @harness_names %{"claude-code" => "Claude Code", "codex" => "Codex"}

  def topic, do: @topic

  @doc "Whether usage is collected: `config :joseph, :usage, enabled:`."
  def enabled?, do: :joseph |> Application.get_env(:usage, []) |> Keyword.get(:enabled, true)

  @doc """
  Records a reading: a map with `:harness`, `:source`, `:observed_at` and
  `:windows` (each with `:window`, `:label`, `:model`, `:minutes`,
  `:percent` and `:resets_at`), and optionally `:account` and `:plan`
  (which identify the account; nil means the source does not say) and
  `:allowed`. Clears the source's error.
  """
  def record(%{harness: harness, source: source, observed_at: observed_at} = reading) do
    {us, _precision} = observed_at.microsecond
    observed_at = %{observed_at | microsecond: {us, 6}}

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
            do: Enum.count(reading.windows, &write_window(harness, source, observed_at, &1)),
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

  defp harness_row(harness), do: Repo.get(Harness, harness) || %Harness{harness: harness}

  # The account and plan, where the reading names them. A change from a
  # known one clears the harness's windows and its errors.
  defp check_account(row, %{account: account} = reading) when is_binary(account) do
    plan = reading[:plan]
    changed? = row.account != nil and (row.account != account or row.plan != plan)

    changes =
      if changed? do
        Repo.delete_all(from w in Window, where: w.harness == ^row.harness)

        %{
          account: account,
          plan: plan,
          changed_at: DateTime.utc_now(),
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
  # keeps it as a sample. True when it was written.
  defp write_window(harness, source, observed_at, reading) do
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

      (current || %Window{harness: harness, window: reading.window})
      |> Ecto.Changeset.change(fields)
      |> Repo.insert_or_update!()

      Repo.insert!(%Sample{
        harness: harness,
        window: reading.window,
        model: reading[:model],
        percent: fields.percent,
        resets_at: reading.resets_at,
        observed_at: observed_at,
        source: source
      })

      true
    end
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
  `:state` and `:stale` (its source failed since, so it is the last figure
  known).

  A window whose reset has passed has the state `reset` and no percent,
  since nothing is known of the new one. An annotation is a map with
  `:kind` (`not_allowed`, `paused`, `signed_out` or `error`) and
  `:message`.
  """
  def current(now \\ DateTime.utc_now()) do
    windows =
      Repo.all(from w in Window, order_by: [w.harness, w.window]) |> Enum.group_by(& &1.harness)

    harnesses = Repo.all(Harness) |> Map.new(&{&1.harness, &1})

    (Map.keys(harnesses) ++ Map.keys(windows))
    |> Enum.uniq()
    |> Enum.sort_by(&{Map.has_key?(@harness_names, &1) |> Kernel.not(), &1})
    |> Enum.map(fn name ->
      row = harnesses[name] || %Harness{harness: name}

      %{
        harness: name,
        name: Map.get(@harness_names, name, name),
        plan: row.plan,
        annotations: annotations(row),
        windows:
          windows
          |> Map.get(name, [])
          |> Enum.sort_by(&order/1)
          |> Enum.map(&window_view(&1, row, now))
      }
    end)
  end

  defp order(%Window{window: "five_hour"}), do: {0, ""}
  defp order(%Window{window: "seven_day"}), do: {1, ""}
  defp order(%Window{window: window}), do: {2, window}

  # A figure whose source failed since is stale: it is the last one known.
  defp window_view(window, row, now) do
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
      stale: Map.has_key?(row.errors || %{}, window.source)
    }
  end

  defp annotations(row) do
    not_allowed =
      if row.allowed == false,
        do: [%{kind: :not_allowed, message: "Codex says this account may not use its plan now"}],
        else: []

    errors =
      for {source, %{"kind" => kind}} <- Enum.sort(row.errors || %{}),
          do: error(source, kind)

    not_allowed ++ errors
  end

  defp error("usage_api", "token_expired"),
    do: %{
      kind: :paused,
      message:
        "Limits paused: Claude Code's access token has lapsed. Claude Code renews it when it next runs."
    }

  defp error("usage_api", kind) when kind in ["sign_in_expired", "sign_in_refused", "signed_out"],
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
            :stale
          ])
          |> Map.merge(%{
            harness: h.harness,
            age_minutes: w.observed_at && div(DateTime.diff(now, w.observed_at), 60)
          })
        end,
      harnesses: Enum.map(harnesses, &Map.take(&1, [:harness, :plan, :annotations]))
    }
  end

  @doc "A source's name as the page says it."
  def source_name("status_line"), do: "Claude Code's status line"
  def source_name("usage_api"), do: "Anthropic's usage endpoint"
  def source_name("app_server"), do: "Codex's app server"
  def source_name(source), do: source

  @doc "Subscribes the caller to `:usage_changed`."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  defp broadcast, do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, :usage_changed)
end
