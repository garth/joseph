defmodule Joseph.Usage do
  @moduledoc """
  How much of each plan's allowance is used: the Claude subscription that
  Claude Code runs on and the ChatGPT plan that Codex runs on.

  A plan has windows, such as five hours and a week, and some have a limit
  for one model as well. Each source of a harness (`sources/0`, read by
  `Joseph.Usage.ClaudeCode` and `Joseph.Usage.Codex` on a timer from
  `Joseph.Usage.Collector`) gives an answer: the windows it knows at one
  moment, with the account and plan it is about. The server keeps each
  source's latest answer on its own (`Joseph.Usage.Source` and its
  `Joseph.Usage.Window` rows), and nothing merges two sources' figures.
  An answer is taken whole or not at all: a source module refuses one
  with any part it cannot read, and a refused or failed reading is kept as
  the source's error and leaves its last answer as it was. Only the same
  source's next valid answer, taken no earlier, replaces it.

  `snapshot/1` decides what each window shows, by these rules:

    * Only the account and plan the newest answer names count. An answer
      that names another is about something else and is left out.
    * An answer that lists every window the plan has (Codex's app server,
      Claude Code's usage cache) says which windows exist when it was
      taken, so a window another source gave earlier and it leaves out is
      left out too.
    * A limit the harness said was reached (`note_failure/3`) holds the
      window at 100% until the reset its message gave. When the message
      gave none, until the reset of a figure whose period it fell in, or
      for the window's length, unless a figure taken after it is about a
      period that began after it.
    * Otherwise the newest figure whose window has not reset wins, from
      whichever source; on a tie, the documented or published source.
    * A figure is `:current` when its reset is known and still to come,
      and use only rises until then, so it is the least that is used. A
      figure with no reset is `:uncertain`: the window may have reset
      since, and it has certainly reset by the figure's time plus the
      window's length (`:resets_by`). A window with nothing current has
      reset (`:reset`), and nothing is known about the new one.

  The accounts are shared with whatever else the user runs on them, so
  none of this says how much a task used. Changes are broadcast on the
  `usage` topic as `:usage_changed`.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Usage.{Collector, Hit, LimitMessage, Source, Window}

  require Logger

  @topic "usage"

  # How long a limit that was hit, or a change of account, stays in the
  # snapshot, how many hits are shown for a harness, and how long one is
  # kept at all.
  @shown_for 7 * 86_400
  @hits_shown 5
  @hits_kept_for 30 * 86_400

  # Sources whose answer lists every window the plan has.
  @full ~w(app_server usage_cache)

  # On a tie of time, the documented or published source wins.
  @rank %{"status_line" => 2, "usage_cache" => 1, "app_server" => 2, "rollout" => 1}

  @sources %{
    "status_line" => %{
      name: "Claude Code's status line",
      about:
        "What Claude Code passes to a status line command, which its documentation " <>
          "describes. It is read from the server's own agents each time one of them " <>
          "gets a reply. It covers the whole plan and has no limit for one model."
    },
    "usage_cache" => %{
      name: "Claude Code's usage cache",
      about:
        "Claude Code's own copy of what its /usage screen shows, in its state file. " <>
          "It has the limits for one model. Nothing documents it, and Claude Code " <>
          "refreshes it only now and then, so look at how old the figure is."
    },
    "app_server" => %{
      name: "Codex's app server",
      about:
        "Codex's answer to account/rateLimits/read, asked for every few minutes. " <>
          "Codex publishes the interface and marks it experimental."
    },
    "rollout" => %{
      name: "Codex's session files",
      about:
        "The limits Codex writes in a session's file after each request to the " <>
          "model. The format of the file is not documented."
    },
    "limit_message" => %{
      name: "the message of a limit that was hit",
      about:
        "The message a harness showed when one of the server's agents stopped on a " <>
          "limit, which says the window is used up and, in Claude Code's case, when it " <>
          "resets. The wording is not documented, and a limit named for a model is " <>
          "taken to be a weekly one."
    }
  }

  @doc "What each source is, by the name a window's `source` holds."
  def sources, do: @sources

  @doc "Whether the server collects usage at all (`config :joseph, :usage, enabled:`)."
  def enabled? do
    :joseph |> Application.get_env(:usage, []) |> Keyword.get(:enabled, true)
  end

  @doc "Subscribes the caller to `:usage_changed`."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "The stored windows of every source, of one harness or of all."
  def windows(harness \\ nil) do
    Window
    |> then(&if(harness, do: where(&1, [w], w.harness == ^harness), else: &1))
    |> order_by([w], asc: w.harness, asc: w.source, asc: w.key)
    |> Repo.all()
  end

  @doc "What is known of each source, of one harness or of all."
  def source_states(harness \\ nil) do
    Source
    |> then(&if(harness, do: where(&1, [s], s.harness == ^harness), else: &1))
    |> order_by([s], asc: s.harness, asc: s.source)
    |> Repo.all()
  end

  @doc """
  Keeps `answer`, the latest answer of `source` for `harness`, in place of
  that source's answer before. An answer is a map with `:observed_at`,
  `:readings` and optionally `:account`, `:plan` and `:allowed`; a reading
  is a map with `:key`, `:label` and `:used_percent`, and optionally
  `:model`, `:window_minutes` and `:resets_at`.

  An answer taken before the stored one changes nothing, and so does the
  same answer again. Either way the source's error, if it had one, is
  cleared. Returns whether anything changed.
  """
  def record(harness, source, %{observed_at: %DateTime{} = at, readings: readings} = answer)
      when is_binary(harness) and is_binary(source) and is_list(readings) do
    at = usec(at)

    {:ok, changed?} =
      Repo.transaction(
        fn ->
          stored = Repo.get_by(Source, harness: harness, source: source)
          rows = Repo.all(from w in Window, where: w.harness == ^harness and w.source == ^source)

          cond do
            stored && stored.observed_at && DateTime.compare(at, stored.observed_at) == :lt ->
              clear_error(stored)

            stored && same_answer?(stored, rows, at, answer) ->
              clear_error(stored)

            true ->
              replace(harness, source, stored, at, answer)
          end
        end,
        mode: :immediate
      )

    if changed?, do: broadcast()
    changed?
  end

  defp replace(harness, source, stored, at, answer) do
    Repo.delete_all(from w in Window, where: w.harness == ^harness and w.source == ^source)

    for reading <- answer.readings do
      Repo.insert!(%Window{
        harness: harness,
        source: source,
        key: reading.key,
        label: reading.label,
        model: reading[:model],
        window_minutes: reading[:window_minutes],
        used_percent: reading.used_percent / 1,
        resets_at: second(reading[:resets_at]),
        observed_at: at
      })
    end

    account = answer[:account]
    before = stored && stored.account

    changed_at =
      if is_binary(before) and is_binary(account) and before != account,
        do: at,
        else: stored && stored.account_changed_at

    (stored || %Source{harness: harness, source: source})
    |> Ecto.Changeset.change(
      observed_at: at,
      account: account,
      account_changed_at: changed_at,
      plan: answer[:plan],
      allowed: answer[:allowed],
      error: nil,
      error_at: nil
    )
    |> Repo.insert_or_update!()

    true
  end

  defp same_answer?(stored, rows, at, answer) do
    stored.observed_at != nil and DateTime.compare(stored.observed_at, at) == :eq and
      stored.account == answer[:account] and stored.plan == answer[:plan] and
      stored.allowed == answer[:allowed] and
      MapSet.new(rows, &content/1) == MapSet.new(answer.readings, &content/1)
  end

  # What a stored row or a reading says, to compare one with the other.
  defp content(reading) do
    {reading.key, reading.label, Map.get(reading, :model), Map.get(reading, :window_minutes),
     reading.used_percent / 1, second(Map.get(reading, :resets_at))}
  end

  defp clear_error(%Source{error: nil}), do: false

  defp clear_error(stored) do
    stored |> Ecto.Changeset.change(error: nil, error_at: nil) |> Repo.update!()
    true
  end

  @doc """
  Keeps that reading `source` failed, with the kind of error and never its
  message. The source's last answer stays as it was. The error is kept
  from when it first happened, until the source answers again. Returns
  whether the error is new.
  """
  def record_failure(harness, source, kind, now \\ DateTime.utc_now()) do
    kind = describe(kind)

    {:ok, changed?} =
      Repo.transaction(
        fn ->
          case Repo.get_by(Source, harness: harness, source: source) do
            %Source{error: ^kind} ->
              false

            stored ->
              (stored || %Source{harness: harness, source: source})
              |> Ecto.Changeset.change(error: kind, error_at: usec(now))
              |> Repo.insert_or_update!()

              true
          end
        end,
        mode: :immediate
      )

    if changed?, do: broadcast()
    changed?
  end

  @doc "The kind of a source's error as text, such as `timeout` or `exited 3`."
  def describe(kind) when is_binary(kind), do: kind
  def describe(kind) when is_atom(kind), do: kind |> inspect() |> String.trim_leading(":")
  def describe({kind, detail}) when is_atom(kind), do: "#{describe(kind)} #{describe(detail)}"
  def describe(kind) when is_integer(kind), do: Integer.to_string(kind)
  def describe(_kind), do: "error"

  @doc """
  Reads every source of every configured harness and keeps what each
  gives. `app_server: false` leaves out the one source that starts a
  program and asks over the network. Returns a list of `{harness,
  source, outcome}`, where the outcome is `:changed`, `:unchanged`,
  `:none` (the source had nothing to say) or `{:error, kind}`.

  A harness has sources only when its real adapter is registered, so
  nothing of the machine's own Claude Code or Codex is read in tests.
  """
  def collect(opts \\ []) do
    for {harness, adapter} <- Application.get_env(:joseph, :harnesses, %{}),
        module = source_module(adapter),
        {source, result} <- read(module, Keyword.put(opts, :stored, stored(harness))) do
      {harness, source, keep(harness, source, result)}
    end
  end

  # When each source's stored answer was taken, so that a source need not
  # read what cannot be newer.
  defp stored(harness) do
    for %Source{observed_at: %DateTime{} = at, source: source} <- source_states(harness),
        into: %{},
        do: {source, at}
  end

  defp source_module(Joseph.Harness.ClaudeCode), do: Joseph.Usage.ClaudeCode
  defp source_module(Joseph.Harness.Codex), do: Joseph.Usage.Codex
  defp source_module(_adapter), do: nil

  # Each module reads its sources one by one (`safely/2`); this is for
  # whatever is left.
  defp read(module, opts) do
    case safely(inspect(module), fn -> module.collect(opts) end) do
      results when is_list(results) -> results
      _error -> []
    end
  end

  defp keep(harness, source, {:ok, answer}) do
    case safely("recording #{harness}'s #{source}", fn -> record(harness, source, answer) end) do
      true -> :changed
      false -> :unchanged
      error -> error
    end
  end

  defp keep(_harness, _source, :none), do: :none

  defp keep(harness, source, {:error, kind}) do
    if safely("recording #{harness}'s #{source}", fn -> record_failure(harness, source, kind) end) ==
         true,
       do: Logger.warning("Usage: #{harness}'s #{source} could not be read (#{describe(kind)})")

    {:error, kind}
  end

  @doc """
  Runs `fun` and returns what it returns, or `{:error, kind}` when it
  raises or exits, after logging that `what` failed. None of the sources
  is a stable interface, so one that breaks gives nothing and leaves the
  others alone. The log names the kind of error and never its message,
  which can hold what was read, such as a value from Claude Code's state
  file.
  """
  def safely(what, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Usage: #{what} failed (#{inspect(error.__struct__)})")
      {:error, error.__struct__}
  catch
    kind, _reason ->
      Logger.warning("Usage: #{what} failed (#{kind})")
      {:error, kind}
  end

  @doc """
  Reads every source now, the app server included. Returns the sources
  that failed, as maps with `:harness`, `:source` and `:error`; an empty
  list when every source answered or had nothing to say.
  """
  def refresh do
    if enabled?() do
      for {harness, source, {:error, kind}} <- collect(),
          do: %{harness: harness, source: source, error: describe(kind)}
    else
      []
    end
  end

  @doc """
  The state of every harness at `now`: a list of maps with `:harness`,
  `:name`, `:plan`, `:windows`, `:hits`, `:allowed` (false when Codex
  says the account may not use its plan's allowance, nil when nothing
  says), `:account_changed_at` (when a source last saw the account change,
  within the last week) and `:errors` (the sources whose last reading
  failed, with `:source`, `:error` and `:since`).

  A window is a map with `:key`, `:label`, `:model`, `:window_minutes`,
  `:state` (see the module's documentation), `:used_percent` (nil once
  the window has reset), `:left_percent`, `:last_used_percent`,
  `:resets_at`, `:resets_in` and `:resets_by`, `:observed_at`, `:age` (in
  seconds) and `:source`.
  """
  def snapshot(now \\ DateTime.utc_now()) do
    rows = Enum.group_by(Repo.all(Window), & &1.harness)
    sources = Enum.group_by(Repo.all(Source), & &1.harness)
    hits = Enum.group_by(recent_hits(now), & &1.harness)

    names =
      (Joseph.Harness.names() ++ Map.keys(rows) ++ Map.keys(sources) ++ Map.keys(hits))
      |> Enum.uniq()
      |> Enum.sort()

    for harness <- names do
      view(
        harness,
        Map.get(rows, harness, []),
        Map.get(sources, harness, []),
        Map.get(hits, harness, []),
        now
      )
    end
  end

  defp view(harness, rows, sources, hits, now) do
    answered = Enum.filter(sources, & &1.observed_at)
    account = newest(answered, :account)
    plan = newest(answered, :plan)

    {live, other} =
      Enum.split_with(answered, fn source ->
        same?(source.account, account) and same?(source.plan, plan)
      end)

    left_out = MapSet.new(other, & &1.source)
    rows = Enum.reject(rows, &(&1.source in left_out))
    rows = Enum.reject(rows, &superseded?(&1, rows, live))
    rows_by_key = Enum.group_by(rows, & &1.key)

    hits_by_key =
      hits
      |> Enum.filter(&(&1.key && same?(&1.account, account)))
      |> Enum.group_by(& &1.key)

    windows =
      (Map.keys(rows_by_key) ++ Map.keys(hits_by_key))
      |> Enum.uniq()
      |> Enum.flat_map(fn key ->
        List.wrap(window(Map.get(rows_by_key, key, []), Map.get(hits_by_key, key, []), now))
      end)
      |> Enum.sort_by(&order/1)

    %{
      harness: harness,
      name: display_name(harness),
      plan: plan,
      allowed: newest(live, :allowed),
      account_changed_at: account_changed_at(live, now),
      windows: windows,
      hits: Enum.take(hits, @hits_shown),
      errors:
        for(
          source <- sources,
          source.error,
          do: %{source: source.source, error: source.error, since: source.error_at}
        )
    }
  end

  # The value of `field` in the newest answer that has one.
  defp newest(sources, field) do
    sources
    |> Enum.reject(&is_nil(Map.get(&1, field)))
    |> Enum.max_by(& &1.observed_at, DateTime, fn -> nil end)
    |> then(&(&1 && Map.get(&1, field)))
  end

  defp same?(value, current), do: is_nil(value) or is_nil(current) or value == current

  defp account_changed_at(sources, now) do
    since = DateTime.add(now, -@shown_for)

    sources
    |> Enum.map(& &1.account_changed_at)
    |> Enum.reject(&(is_nil(&1) or DateTime.compare(&1, since) == :lt))
    |> Enum.max(DateTime, fn -> nil end)
  end

  # A figure is superseded when a full answer taken after it leaves its
  # window out: the window was not running then.
  defp superseded?(row, rows, sources) do
    Enum.any?(sources, fn source ->
      source.source in @full and source.source != row.source and
        DateTime.compare(source.observed_at, row.observed_at) == :gt and
        not Enum.any?(rows, &(&1.source == source.source and &1.key == row.key))
    end)
  end

  defp window(rows, hits, now) do
    current = Enum.filter(rows, &current?(&1, now))

    cond do
      hit = in_force(hits, rows, now) -> hit_window(hit, rows, now)
      current != [] -> reading_window(Enum.max_by(current, &rank/1, &newer?/2), now)
      rows != [] -> reset_window(Enum.max_by(rows, &rank/1, &newer?/2), now)
      true -> nil
    end
  end

  defp rank(row), do: {row.observed_at, Map.get(@rank, row.source, 0)}

  defp newer?({at, rank}, {other_at, other_rank}) do
    case DateTime.compare(at, other_at) do
      :gt -> true
      :lt -> false
      :eq -> rank >= other_rank
    end
  end

  defp current?(%{resets_at: %DateTime{} = at}, now), do: DateTime.compare(at, now) == :gt

  defp current?(row, now) do
    case resets_by(row) do
      nil -> false
      by -> DateTime.compare(by, now) == :gt
    end
  end

  # When a figure with no reset has certainly reset: the window's length
  # after it was taken.
  defp resets_by(%{window_minutes: minutes, observed_at: seen}) when is_integer(minutes),
    do: DateTime.add(seen, minutes * 60)

  defp resets_by(_row), do: nil

  # The newest hit of a window, and until when it holds the window at
  # 100%: `{hit, resets_at, exact?}`, or nil when it no longer does.
  defp in_force([], _rows, _now), do: nil

  defp in_force(hits, rows, now) do
    hit = Enum.max_by(hits, & &1.inserted_at, DateTime)
    at = hit.inserted_at

    {until, exact?} =
      cond do
        hit.resets_at ->
          {hit.resets_at, true}

        new_period?(hit, rows) ->
          {nil, false}

        bracket = Enum.find(rows, &in_period?(&1, hit)) ->
          {bracket.resets_at, true}

        minutes = hit.window_minutes ->
          {DateTime.add(at, minutes * 60), false}

        true ->
          {nil, false}
      end

    if until && DateTime.compare(until, now) == :gt, do: {hit, until, exact?}
  end

  # When a figure's period began: its reset less the window's length.
  defp period_start(%{resets_at: %DateTime{} = at, window_minutes: minutes}, hit) do
    case minutes || hit.window_minutes do
      nil -> nil
      minutes -> DateTime.add(at, -minutes * 60)
    end
  end

  defp period_start(_row, _hit), do: nil

  # A figure taken after the hit, about a period that began after it.
  defp new_period?(hit, rows) do
    Enum.any?(rows, fn row ->
      start = period_start(row, hit)

      DateTime.compare(row.observed_at, hit.inserted_at) == :gt and start != nil and
        DateTime.compare(start, hit.inserted_at) == :gt
    end)
  end

  # A figure whose period the hit fell in.
  defp in_period?(row, hit) do
    start = period_start(row, hit)

    start != nil and DateTime.compare(start, hit.inserted_at) != :gt and
      DateTime.compare(row.resets_at, hit.inserted_at) == :gt
  end

  defp hit_window({hit, until, exact?}, rows, now) do
    like = List.first(rows)

    %{
      key: hit.key,
      label: hit.label || (like && like.label) || hit.key,
      model: hit.window_model || (like && like.model),
      window_minutes: hit.window_minutes || (like && like.window_minutes),
      state: if(exact?, do: :current, else: :uncertain),
      used_percent: 100.0,
      left_percent: 0.0,
      last_used_percent: 100.0,
      resets_at: if(exact?, do: until),
      resets_in: if(exact?, do: DateTime.diff(until, now)),
      resets_by: if(exact?, do: nil, else: until),
      observed_at: hit.inserted_at,
      age: max(DateTime.diff(now, hit.inserted_at), 0),
      source: "limit_message"
    }
  end

  defp reading_window(row, now) do
    exact? = row.resets_at != nil

    %{
      key: row.key,
      label: row.label,
      model: row.model,
      window_minutes: row.window_minutes,
      state: if(exact?, do: :current, else: :uncertain),
      used_percent: row.used_percent,
      left_percent: left(row.used_percent),
      last_used_percent: row.used_percent,
      resets_at: row.resets_at,
      resets_in: if(exact?, do: DateTime.diff(row.resets_at, now)),
      resets_by: if(exact?, do: nil, else: resets_by(row)),
      observed_at: row.observed_at,
      age: max(DateTime.diff(now, row.observed_at), 0),
      source: row.source
    }
  end

  defp reset_window(row, now) do
    %{
      key: row.key,
      label: row.label,
      model: row.model,
      window_minutes: row.window_minutes,
      state: :reset,
      used_percent: nil,
      left_percent: nil,
      last_used_percent: row.used_percent,
      resets_at: row.resets_at,
      resets_in: nil,
      resets_by: nil,
      observed_at: row.observed_at,
      age: max(DateTime.diff(now, row.observed_at), 0),
      source: row.source
    }
  end

  defp left(used), do: used |> then(&(100 - &1)) |> max(0.0) |> min(100.0)

  # The short windows first, and the whole plan before one model.
  defp order(window), do: {window.window_minutes || 1_000_000, window.model != nil, window.key}

  defp display_name("claude-code"), do: "Claude"
  defp display_name("codex"), do: "Codex"
  defp display_name(harness), do: harness

  @doc "The limits hit in the last week, newest first."
  def recent_hits(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@shown_for)

    Repo.all(from h in Hit, where: h.inserted_at >= ^since, order_by: [desc: h.inserted_at])
  end

  @doc """
  Looks at a turn that failed, as `Joseph.Harness.turn_failure/2` gave it.
  When the error is a limit of the plan it is kept as a hit, the sources
  are read again soon, and the answer is `{:limit, usage}` with the
  harness's part of `for_agent/1` and `:hit`, for the report upstream.
  `:hit` has the limit's name and reset as the message gives them, and
  `:reached`, true when the harness said the limit was reached rather
  than that a request was turned away for a moment. Anything else, and
  everything while usage tracking is off, is `:ok`.

  `Joseph.Usage.LimitMessage` reads the message for the limit's name, the
  window it is and its reset. A hit that names a window holds it at 100%
  in `snapshot/1` until the window resets.
  """
  def note_failure(%Session{harness: harness} = session, %{} = failure, now \\ DateTime.utc_now()) do
    if enabled?() and is_binary(harness) and limit_error?(harness, failure) do
      message = failure[:message] && String.slice(to_string(failure[:message]), 0, 500)
      said = message && LimitMessage.parse(harness, message, now)

      Repo.insert!(%Hit{
        harness: harness,
        model: session.model_in_use || session.model,
        session_id: session.id,
        session_name: session.name,
        error: if(is_binary(failure[:error]), do: failure[:error]),
        message: message,
        limit: said && said.limit,
        resets_at: said && second(said.resets_at),
        key: said && said.key,
        label: said && said.label,
        window_model: said && said.model,
        window_minutes: said && said.window_minutes,
        account: harness |> source_states() |> Enum.filter(& &1.observed_at) |> newest(:account),
        inserted_at: usec(now)
      })

      Repo.delete_all(from h in Hit, where: h.inserted_at < ^DateTime.add(now, -@hits_kept_for))

      broadcast()
      Collector.refresh_soon()

      usage = now |> snapshot() |> Enum.find(&(&1.harness == harness))

      hit = %{
        limit: said && said.limit,
        resets_at: iso(said && said.resets_at),
        reached: reached?(failure, said)
      }

      {:limit, usage && Map.put(agent_harness(usage), :hit, hit)}
    else
      :ok
    end
  rescue
    error ->
      Logger.warning("Usage: could not note a failed turn (#{inspect(error.__struct__)})")
      :ok
  end

  # Whether the harness said outright that the plan's limit was reached,
  # as against a request turned away for a moment: Claude Code's and
  # Codex's "You've hit your ... limit", or Codex's usage_limit_exceeded.
  defp reached?(failure, said) do
    said != nil or
      (is_binary(failure[:error]) and
         failure[:error] |> String.downcase() |> String.replace("_", "") == "usagelimitexceeded")
  end

  @doc """
  Whether a failed turn's error is a limit of the plan. Claude Code calls
  it `rate_limit`, which also covers a request the API turned away for a
  moment; Codex has `usage_limit_exceeded` and `rate_limit_exceeded`.
  """
  def limit_error?(harness, %{} = failure) do
    error = failure[:error]
    code = if is_binary(error), do: error |> String.downcase() |> String.replace("_", "")
    message = if is_binary(failure[:message]), do: failure[:message], else: ""

    case harness do
      "codex" ->
        code in ["usagelimitexceeded", "ratelimitexceeded"] or
          (code == nil and message =~ ~r/usage limit|rate limit/i)

      _ ->
        code == "ratelimit"
    end
  end

  @doc """
  The snapshot as an agent is given it: plain maps with times in ISO 8601
  and durations in minutes, and what each source is.
  """
  def for_agent(now \\ DateTime.utc_now()) do
    harnesses = now |> snapshot() |> Enum.map(&agent_harness/1)
    used = for harness <- harnesses, window <- harness.windows, uniq: true, do: window.source

    %{
      now: iso(now),
      harnesses: harnesses,
      sources: Map.new(Map.take(@sources, used), fn {key, source} -> {key, source.about} end)
    }
  end

  defp agent_harness(harness) do
    %{
      harness: harness.harness,
      plan: harness.plan,
      ordinary_usage_allowed: harness.allowed,
      account_changed_at: iso(harness.account_changed_at),
      windows: Enum.map(harness.windows, &agent_window/1),
      source_errors:
        for error <- harness.errors do
          %{source: error.source, error: error.error, since: iso(error.since)}
        end,
      recent_limit_hits:
        for hit <- harness.hits do
          %{
            at: iso(hit.inserted_at),
            model: hit.model,
            task: hit.session_name,
            task_id: hit.session_id,
            limit: hit.limit,
            window: hit.key,
            resets_at: iso(hit.resets_at),
            message: hit.message
          }
        end
    }
  end

  defp agent_window(%{state: :reset} = window) do
    %{
      window: window.key,
      label: window.label,
      model: window.model,
      state: "reset",
      used_percent: nil,
      left_percent: nil,
      note: reset_note(window),
      observed_at: iso(window.observed_at),
      age_minutes: div(window.age, 60),
      source: window.source
    }
  end

  defp agent_window(window) do
    base = %{
      window: window.key,
      label: window.label,
      model: window.model,
      state: Atom.to_string(window.state),
      used_percent: window.used_percent,
      left_percent: window.left_percent,
      resets_at: iso(window.resets_at),
      resets_in_minutes: window.resets_in && div(window.resets_in, 60),
      observed_at: iso(window.observed_at),
      age_minutes: div(window.age, 60),
      source: window.source
    }

    if window.state == :uncertain,
      do: Map.merge(base, %{resets_by: iso(window.resets_by), note: uncertain_note(window)}),
      else: base
  end

  # The plans are shared, so nothing is said about how much of the new
  # window has gone since.
  defp reset_note(window) do
    since =
      if window.resets_at,
        do: "This window reset at #{iso(window.resets_at)}",
        else: "This window has reset at least once"

    since <>
      ", after the last reading (#{percent(window.last_used_percent)} used then, " <>
      "#{div(window.age, 60)} minutes ago). Nothing is known about the new window, " <>
      "which other things on the account may have used since: refresh for a figure."
  end

  defp uncertain_note(window) do
    "No reset time is known for this figure, so the window may have reset since it was " <>
      "taken, and the figure is neither the least nor the most that is used now. " <>
      "The window has certainly reset by #{iso(window.resets_by) || "an unknown time"}."
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp percent(nil), do: "an unknown share"
  defp percent(used), do: "#{round(used)}%"

  defp second(nil), do: nil
  defp second(%DateTime{} = at), do: DateTime.truncate(at, :second)

  defp usec(nil), do: nil
  defp usec(%DateTime{microsecond: {micro, _precision}} = at), do: %{at | microsecond: {micro, 6}}

  defp broadcast, do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, :usage_changed)
end
