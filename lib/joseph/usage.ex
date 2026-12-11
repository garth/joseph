defmodule Joseph.Usage do
  @moduledoc """
  How much of each plan's allowance is used: the Claude subscription that
  Claude Code runs on and the ChatGPT plan that Codex runs on.

  A plan has windows, such as five hours and a week, and some have a limit
  for one model as well. For each window the server keeps the latest
  figure it has seen (`Joseph.Usage.Window`): the percentage used, when
  the window resets, when the figure was taken and which source gave it.
  The sources are read by `Joseph.Usage.ClaudeCode` and
  `Joseph.Usage.Codex`, on a timer by `Joseph.Usage.Collector`, and
  `sources/0` says what each one is and how far to trust it. Where two
  sources give the same window, `record/3` keeps the newer figure, except
  that within one period of the window use only rises, so a lower figure
  never takes the place of a higher one before the window resets.

  A figure is only as new as `observed_at`. Use only goes up until the
  window resets, so an old figure is the least that is used. Once
  `resets_at` has passed, or when no reset is known and the figure is
  older than the window is long, the figure is about a window that is
  over, and `snapshot/1` gives the window the state `:reset` with nothing
  known about the new one.

  A turn that fails because a limit was reached is kept too
  (`note_failure/2`, `Joseph.Usage.Hit`), which says something where no
  source gives a figure, as for a limit on one model that Claude Code has
  not fetched.

  The accounts are shared with whatever else the user runs on them, so
  none of this says how much a task used. Changes are broadcast on the
  `usage` topic as `:usage_changed`.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Usage.{Collector, Hit, LimitMessage, Window}

  require Logger

  @topic "usage"

  # How long a limit that was hit stays in the snapshot, how many are
  # shown for a harness, and how long one is kept at all.
  @hits_shown_for 7 * 86_400
  @hits_shown 5
  @hits_kept_for 30 * 86_400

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

  @doc "The stored windows, of one harness or of all."
  def windows(harness \\ nil) do
    Window
    |> then(&if(harness, do: where(&1, [w], w.harness == ^harness), else: &1))
    |> order_by([w], asc: w.harness, asc: w.key)
    |> Repo.all()
  end

  @doc """
  Takes readings of a harness's windows and keeps what they add to what
  is stored. A reading is a map with `:key`, `:label`, `:used_percent`,
  `:observed_at` and `:source`, and optionally `:model`,
  `:window_minutes`, `:resets_at` and `:plan`.

  Readings of one window from different sources are put together by
  these rules, the first that applies deciding:

    * A reading taken no later than the stored figure changes nothing.
    * A reading of an older plan than the harness's latest changes
      nothing, and one of another plan than the stored figure's replaces
      it.
    * A reading about an earlier period of the window than the stored
      figure (it resets more than an hour before) changes nothing, and
      one about a later period replaces it. When either reset is not
      known, the stored period lasts until its reset, or failing that
      for the window's length from when it was seen.
    * Within one period use only rises, so a reading that says less is
      used than the stored figure changes nothing. A redrawn status
      line, or a cache fetched before a limit was hit, cannot lower a
      window below what was seen. A reading with no reset takes the
      stored one.

  With `:replaces`, a list of sources, and `:observed_at`, the readings
  are everything those sources know: a stored window that came from one
  of them, is not among the readings and is older than `:observed_at` is
  removed. That is how a window goes when a plan changes. An empty list
  removes nothing, since it more likely means the source's answer has
  changed shape than that the plan has no windows.

  The rows are read and written in one immediate transaction, so two
  callers at once take turns. Returns how many rows were written or
  removed.
  """
  def record(harness, readings, opts \\ []) when is_binary(harness) and is_list(readings) do
    replaces = Keyword.get(opts, :replaces, [])
    observed_at = opts |> Keyword.get(:observed_at) |> usec()

    {:ok, changed} =
      Repo.transaction(
        fn ->
          rows = windows(harness)
          stored = Map.new(rows, &{&1.key, &1})
          plan = latest_plan(rows)

          written =
            Enum.count(readings, fn reading ->
              not older_plan?(reading, plan) and write(harness, reading, stored[reading.key])
            end)

          written + remove(harness, readings, replaces, observed_at)
        end,
        mode: :immediate
      )

    if changed > 0, do: broadcast()
    changed
  end

  defp write(harness, reading, nil) do
    Repo.insert!(struct(Window, [harness: harness] ++ fields(reading, nil)))
    true
  end

  defp write(_harness, reading, %Window{} = stored) do
    case take(reading, stored) do
      false ->
        false

      same_period? ->
        base = if same_period? == :same, do: stored

        stored
        |> Ecto.Changeset.change(Map.new(fields(reading, base, stored.plan)))
        |> Repo.update!()

        true
    end
  end

  # Whether a reading takes the place of the stored figure: false, or
  # `:same` or `:new` for the period it is about.
  defp take(reading, stored) do
    cond do
      DateTime.compare(usec(reading.observed_at), stored.observed_at) != :gt -> false
      other_plan?(reading[:plan], stored.plan) -> :new
      true -> rises(period(reading, stored), reading, stored)
    end
  end

  defp rises(:earlier, _reading, _stored), do: false
  defp rises(:later, _reading, _stored), do: :new

  defp rises(:same, reading, stored),
    do: (reading.used_percent || 0) >= (stored.used_percent || 0) && :same

  # Sources give the same reset a few seconds apart; a later period of
  # any window resets at least five hours later.
  @same_reset 3_600

  defp period(reading, stored) do
    case {reading[:resets_at], stored.resets_at} do
      {%DateTime{} = new, %DateTime{} = old} ->
        diff = DateTime.diff(new, old)

        cond do
          diff < -@same_reset -> :earlier
          diff > @same_reset -> :later
          true -> :same
        end

      _ ->
        ends = ends_at(stored)
        if ends && DateTime.compare(ends, reading.observed_at) != :gt, do: :later, else: :same
    end
  end

  # When a stored figure stops being about the window that is running:
  # its reset, or when that is not known, the window's length after it
  # was seen, by which time the window has certainly reset at least once.
  defp ends_at(%{resets_at: %DateTime{} = at}), do: at

  defp ends_at(%{window_minutes: minutes, observed_at: seen}) when is_integer(minutes),
    do: DateTime.add(seen, minutes * 60)

  defp ends_at(_row), do: nil

  defp other_plan?(new, old), do: is_binary(new) and is_binary(old) and new != old

  # The plan the harness's newest figure was taken on, and when.
  defp latest_plan(rows) do
    rows
    |> Enum.filter(& &1.plan)
    |> Enum.max_by(& &1.observed_at, DateTime, fn -> nil end)
    |> then(&(&1 && {&1.plan, &1.observed_at}))
  end

  # A reading from before the plan changed, such as an old session file
  # after the app server has given the new plan, is about windows that
  # are gone.
  defp older_plan?(reading, {plan, at}),
    do:
      other_plan?(reading[:plan], plan) and
        DateTime.compare(usec(reading.observed_at), at) == :lt

  defp older_plan?(_reading, nil), do: false

  defp fields(reading, same_period, known_plan \\ nil) do
    resets_at = reading[:resets_at] || (same_period && same_period.resets_at)

    [
      key: reading.key,
      label: reading.label,
      model: reading[:model],
      window_minutes: reading[:window_minutes],
      used_percent: reading.used_percent && reading.used_percent / 1,
      resets_at: resets_at && DateTime.truncate(resets_at, :second),
      observed_at: usec(reading.observed_at),
      source: reading.source,
      # A source that does not know the plan leaves the one known.
      plan: reading[:plan] || known_plan
    ]
  end

  defp remove(_harness, [], _replaces, _observed_at), do: 0
  defp remove(_harness, _readings, [], _observed_at), do: 0
  defp remove(_harness, _readings, _replaces, nil), do: 0

  defp remove(harness, readings, replaces, observed_at) do
    keys = Enum.map(readings, & &1.key)

    {count, _} =
      Repo.delete_all(
        from w in Window,
          where:
            w.harness == ^harness and w.source in ^replaces and w.key not in ^keys and
              w.observed_at < ^observed_at
      )

    count
  end

  defp usec(nil), do: nil
  defp usec(%DateTime{microsecond: {micro, _precision}} = at), do: %{at | microsecond: {micro, 6}}

  @doc """
  Reads every source of every configured harness and records what it
  finds. `app_server: false` leaves out the one source that starts a
  program and asks over the network. Returns how many rows changed.

  A harness has sources only when its real adapter is registered, so
  nothing of the machine's own Claude Code or Codex is read in tests.
  """
  def collect(opts \\ []) do
    for {harness, adapter} <- Application.get_env(:joseph, :harnesses, %{}),
        module = source_module(adapter),
        batch <- read(module, opts),
        reduce: 0 do
      changed ->
        changed +
          safely("recording #{harness}'s usage", 0, fn ->
            record(harness, batch.readings,
              replaces: batch.replaces,
              observed_at: batch.observed_at
            )
          end)
    end
  end

  defp source_module(Joseph.Harness.ClaudeCode), do: Joseph.Usage.ClaudeCode
  defp source_module(Joseph.Harness.Codex), do: Joseph.Usage.Codex
  defp source_module(_adapter), do: nil

  # Each module reads its sources one by one (`safely/3`); this is for
  # whatever is left.
  defp read(module, opts), do: safely(inspect(module), [], fn -> module.collect(opts) end)

  @doc """
  Runs `fun`, and when it raises or exits logs that `what` failed and
  returns `default`. None of the sources is a stable interface, so one
  that breaks gives nothing and leaves the others alone. The log names
  the kind of error and never its message, which can hold what was read,
  such as a value from Claude Code's state file.
  """
  def safely(what, default, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Usage: #{what} failed (#{inspect(error.__struct__)})")
      default
  catch
    kind, _reason ->
      Logger.warning("Usage: #{what} failed (#{kind})")
      default
  end

  @doc "Reads every source now, the app server included, and returns `snapshot/0`."
  def refresh do
    if enabled?(), do: collect()
    snapshot()
  end

  @doc """
  The state of every harness at `now`: a list of maps with `:harness`,
  `:name`, `:plan`, `:windows` and `:hits`.

  A window is a map with the stored fields and `:state`, `:left_percent`,
  `:resets_in` and `:age` (both in seconds). Its state is `:current`, or
  `:reset` when `resets_at` has passed, or when no reset is known and the
  figure is older than the window is long: the figure is then about a
  window that is over, `:used_percent` is nil and `:last_used_percent`
  has what it was.
  """
  def snapshot(now \\ DateTime.utc_now()) do
    stored = Enum.group_by(windows(), & &1.harness)
    hits = Enum.group_by(recent_hits(now), & &1.harness)

    names =
      (Joseph.Harness.names() ++ Map.keys(stored) ++ Map.keys(hits)) |> Enum.uniq() |> Enum.sort()

    for harness <- names do
      rows = Map.get(stored, harness, [])

      %{
        harness: harness,
        name: display_name(harness),
        plan:
          rows |> Enum.sort_by(& &1.observed_at, {:desc, DateTime}) |> Enum.find_value(& &1.plan),
        windows: rows |> Enum.map(&window(&1, now)) |> Enum.sort_by(&order/1),
        hits: hits |> Map.get(harness, []) |> Enum.take(@hits_shown)
      }
    end
  end

  defp window(%Window{} = row, now) do
    ends = ends_at(row)
    reset? = ends != nil and DateTime.compare(ends, now) != :gt

    %{
      key: row.key,
      label: row.label,
      model: row.model,
      window_minutes: row.window_minutes,
      state: if(reset?, do: :reset, else: :current),
      used_percent: if(reset?, do: nil, else: row.used_percent),
      left_percent: if(reset? or row.used_percent == nil, do: nil, else: left(row.used_percent)),
      last_used_percent: row.used_percent,
      resets_at: row.resets_at,
      resets_in: if(row.resets_at && not reset?, do: DateTime.diff(row.resets_at, now)),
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
    since = DateTime.add(now, -@hits_shown_for)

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

  `Joseph.Usage.LimitMessage` reads the message for the limit's name and
  its reset time. When it names a window, that window is recorded as used
  up, from the source `limit_message`.
  """
  def note_failure(%Session{harness: harness} = session, %{} = failure, now \\ DateTime.utc_now()) do
    if enabled?() and is_binary(harness) and limit_error?(harness, failure) do
      message = failure[:message] && String.slice(to_string(failure[:message]), 0, 500)
      said = message && LimitMessage.parse(harness, message, now)

      Repo.insert!(%Hit{
        harness: session.harness,
        model: session.model_in_use || session.model,
        session_id: session.id,
        session_name: session.name,
        error: if(is_binary(failure[:error]), do: failure[:error]),
        message: message,
        limit: said && said.limit,
        resets_at: said && said.resets_at && DateTime.truncate(said.resets_at, :second),
        inserted_at: usec(now)
      })

      Repo.delete_all(from h in Hit, where: h.inserted_at < ^DateTime.add(now, -@hits_kept_for))

      # A message that names the window says it is used up until it
      # resets, which is newer than any other figure for it.
      if said && said.key do
        record(harness, [
          %{
            key: said.key,
            label: said.label,
            model: said.model,
            window_minutes: said.window_minutes,
            used_percent: 100.0,
            resets_at: said.resets_at,
            observed_at: now,
            source: "limit_message"
          }
        ])
      end

      broadcast()
      Collector.refresh_soon()

      usage = now |> snapshot() |> Enum.find(&(&1.harness == session.harness))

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
      now: DateTime.to_iso8601(DateTime.truncate(now, :second)),
      harnesses: harnesses,
      sources: Map.new(Map.take(@sources, used), fn {key, source} -> {key, source.about} end)
    }
  end

  defp agent_harness(harness) do
    %{
      harness: harness.harness,
      plan: harness.plan,
      windows: Enum.map(harness.windows, &agent_window/1),
      recent_limit_hits:
        for hit <- harness.hits do
          %{
            at: DateTime.to_iso8601(DateTime.truncate(hit.inserted_at, :second)),
            model: hit.model,
            task: hit.session_name,
            task_id: hit.session_id,
            limit: hit.limit,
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
      used_percent: nil,
      left_percent: nil,
      note: reset_note(window),
      observed_at: iso(window.observed_at),
      age_minutes: div(window.age, 60),
      source: window.source
    }
  end

  defp agent_window(window) do
    %{
      window: window.key,
      label: window.label,
      model: window.model,
      used_percent: window.used_percent,
      left_percent: window.left_percent,
      resets_at: iso(window.resets_at),
      resets_in_minutes: window.resets_in && div(window.resets_in, 60),
      observed_at: iso(window.observed_at),
      age_minutes: div(window.age, 60),
      source: window.source
    }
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

  defp iso(nil), do: nil
  defp iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp percent(nil), do: "an unknown share"
  defp percent(used), do: "#{round(used)}%"

  defp broadcast, do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, :usage_changed)
end
