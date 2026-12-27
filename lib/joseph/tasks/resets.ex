defmodule Joseph.Tasks.Resets do
  @moduledoc """
  Starts work again that a harness's usage limit stopped, once the limit
  has reset.

  A task waits when its session's row names a harness in `wait_for`: an
  idle task whose turn failed on a limit (`limit_error?/1`), or a queued
  one that was asked to start after the reset. `wait_until` is when it is
  tried again. For a failed turn it comes from the error's text when that
  names its time zone (`from_text/2`), and otherwise from the usage
  figures (`Joseph.Usage.full_until/3`), read again first. With neither it
  is `:unknown_pause` from now. `:margin` is added to a reset time.

  `run/1` makes one pass. It works out the times that are not known yet,
  and for each harness looks at the tasks whose time has come, by
  priority and then age. One whose allowance is still used up is moved to
  the new reset. Otherwise one is let go: an idle task is told to carry
  on, a queued one is left to `Joseph.Tasks.Dispatcher`. The next one of
  that harness is let go only once the harness is no longer busy
  (`busy?/2`), so that they do not use up the new window together.

  A task that was let go and is stopped by the limit again shows that the
  reset had not come. Its session calls `put_off/4` before it goes idle,
  which moves the harness's other waiting tasks, so that a wrong time
  costs one task its try and not all of them. Those of another model
  keep their time only when the error names the stopped task's model.

  Everything is read from the database, so a restart loses nothing. The
  process runs a pass every `config :joseph, :limit_resume, tick:`
  milliseconds (a minute; `nil`, as in tests, means only when asked) and
  when `kick/0` is called. The changes to a session are made in its own
  process (`Joseph.Sessions.limit_wait/2`), and a session that does not
  answer is passed over until the next pass.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Joseph.Failure
  alias Joseph.Repo
  alias Joseph.Schedules.Zone
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Usage

  @defaults [
    margin: :timer.minutes(3),
    unknown_pause: :timer.minutes(15),
    hold: :timer.hours(1),
    tick: :timer.minutes(1)
  ]
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  # No limit takes longer than this to reset, in seconds.
  @furthest 8 * 86_400
  # A reset time no further back than this, in seconds, is the reset that
  # has just happened.
  @just_past 5 * 60

  # "resets 9pm (America/Chicago)" and "resets Dec 13, 9:30pm (Europe/Lisbon)".
  @text ~r/[Rr]esets?(?: at)? (?:([A-Z][a-z]{2})[a-z]* (\d{1,2}),? (?:at )?)?(\d{1,2})(?::(\d{2}))? ?([ap]m) \(([A-Za-z0-9_\/+-]+)\)/

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "A setting from `config :joseph, :limit_resume`, in milliseconds."
  def setting(key),
    do: :joseph |> Application.get_env(:limit_resume, []) |> Keyword.get(key, @defaults[key])

  @doc "Asks for a pass, without waiting for it."
  def kick, do: GenServer.cast(__MODULE__, :run)

  @doc "Whether a turn that failed with `error` stopped on a usage limit."
  def limit_error?(error), do: Usage.limit_error?(error)

  @doc """
  The reset time an error's text gives, in UTC, or nil. Only a time that
  names its zone is taken, as Claude Code's does. A time without one, as
  in Codex's text, is in the zone of the agent's process, which the
  server does not go by. A time of day that passed in the last five
  minutes is today's, so the result can be a little before `now`.
  """
  def from_text(text, now \\ DateTime.utc_now())

  def from_text(text, %DateTime{} = now) when is_binary(text) do
    with [_all, month, day, hour, minute, half, zone] <- Regex.run(@text, text),
         true <- Zone.valid?(zone),
         hour = String.to_integer(hour),
         true <- hour in 1..12,
         {:ok, time} <-
           Time.new(
             rem(hour, 12) + if(half == "pm", do: 12, else: 0),
             if(minute == "", do: 0, else: String.to_integer(minute)),
             0
           ),
         today = now |> Zone.local(zone) |> DateTime.to_date(),
         {:ok, days} <- days(month, day, today) do
      # A day that has just passed would otherwise be taken for next
      # year's, and a time read a moment after it for tomorrow's.
      days
      |> Enum.flat_map(&Zone.instants(NaiveDateTime.new!(&1, time), zone))
      |> Enum.find(&(DateTime.diff(&1, now) in -@just_past..@furthest))
    else
      _ -> nil
    end
  end

  def from_text(_text, _now), do: nil

  # The days the text can mean: today or tomorrow for a time alone, and
  # the named day this year or next.
  defp days("", "", today), do: {:ok, [today, Date.add(today, 1)]}

  defp days(month, day, today) do
    with index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)) do
      years = [today.year, today.year + 1]
      dates = Enum.map(years, &Date.new(&1, index + 1, String.to_integer(day)))
      {:ok, for({:ok, date} <- dates, do: date)}
    end
  end

  @doc """
  When a task of `harness` that asks to start after the reset may start:
  `{:ok, at}` when the allowance is known to be used up, from the usage
  figures or because another task of the harness waits whose model
  shares the limit, or `:now`.
  """
  def start_after(harness, model, now \\ DateTime.utc_now()) do
    others = for task <- waiting(harness), same_limit?(model(task), model), do: task.wait_until

    case {Usage.full_until(harness, model, now), others} do
      {%DateTime{} = full, _others} ->
        {:ok, with_margin(full)}

      {nil, []} ->
        :now

      {nil, others} ->
        {:ok,
         others
         |> Enum.reject(&is_nil/1)
         |> Enum.max(DateTime, fn -> later(now, :unknown_pause) end)}
    end
  end

  @doc """
  Whether `harness` is busy with a new allowance: a task of it that a
  pass let go has not come to rest. The task counts from the moment it is
  let go, whether or not it has started or been given its message, until
  its turn is over, which is when it is next `idle` or closed (its row
  loses `wait_released_at` then). A pause to ask a question is part of
  the turn. One that is marked `stalled` or `blocked`, or was let go
  longer than `:hold` ago, no longer counts, so that a task that hangs
  does not keep the others waiting for good.
  """
  def busy?(harness, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -setting(:hold), :millisecond)

    Repo.exists?(
      from s in Session,
        where: s.harness == ^harness and s.wait_released_at > ^since,
        where: is_nil(s.attention) or s.attention not in ["stalled", "blocked"]
    )
  end

  @doc """
  Moves the tasks that wait for the limit of `harness`, because a task
  that was let go has just been stopped by the limit again: to `at`, the
  reset its error names, with the margin, or by `:unknown_pause` from
  `now` when it names none that is still to come. A task that already
  waits for a later time keeps it. So does one of another model than
  `model`, but only when `text`, the error's own, names `model`: the
  limits that name no model are shared by all of a plan's models.
  """
  def put_off(harness, model, at, text, now \\ DateTime.utc_now()) do
    {at, basis} =
      if at && DateTime.compare(at, now) == :gt,
        do: {with_margin(at), "error"},
        else: {later(now, :unknown_pause), "assumed"}

    shared? = not names?(text, model, harness)

    for task <- waiting(harness),
        shared? or same_limit?(model(task), model),
        task.wait_until == nil or DateTime.compare(task.wait_until, at) == :lt,
        do: change(task, {:until, at, basis, task.wait_until})

    :ok
  end

  @doc "Makes one pass over the tasks that wait, as at `now`."
  def run(now \\ DateTime.utc_now()) do
    from(s in Session,
      where: not is_nil(s.wait_for) and s.status in ["queued", "idle"],
      order_by: [desc: s.priority, asc: s.created_at, asc: s.id]
    )
    |> Repo.all()
    |> Enum.group_by(& &1.wait_for)
    |> Enum.each(fn {harness, tasks} -> safely(fn -> pass(harness, tasks, now) end) end)
  end

  defp pass(harness, tasks, now) do
    {unknown, known} = Enum.split_with(tasks, &is_nil(&1.wait_until))
    due = Enum.filter(known, &(DateTime.compare(&1.wait_until, now) != :gt))

    # The figures are read again before they are gone by, within the
    # collector's own limits on how often.
    if unknown != [] or due != [], do: Usage.refresh([harness], wait: true)

    for task <- unknown do
      {at, basis} =
        case Usage.full_until(harness, model(task), now) do
          nil -> {later(now, :unknown_pause), "assumed"}
          full -> {with_margin(full), "usage"}
        end

      change(task, {:until, at, basis, nil})
    end

    # One at a time. A task that could not be let go leaves the turn to
    # the next one.
    Enum.reduce(due, due != [] and busy?(harness, now), fn task, busy? ->
      case Usage.full_until(harness, model(task), now) do
        nil ->
          busy? or match?({:ok, _session}, change(task, {:resume, task.wait_until, now}))

        full ->
          change(task, {:until, with_margin(full), "usage", task.wait_until})
          busy?
      end
    end)
  end

  # A session that does not answer is passed over, so that one cannot
  # hold up the others. The next pass tries it again.
  defp change(task, change) do
    Sessions.limit_wait(task.id, change)
  catch
    :exit, reason ->
      Logger.warning(
        "Limit resets: task #{task.id} did not answer. " <>
          Failure.describe(:exit, reason, __STACKTRACE__)
      )

      {:error, :unanswered}
  end

  defp waiting(harness), do: Repo.all(from s in Session, where: s.wait_for == ^harness)

  defp model(task), do: task.model_in_use || task.model

  # Whether two tasks' models share a limit: the same model, by its short
  # name or its full one, or either left to the harness.
  defp same_limit?(nil, _model), do: true
  defp same_limit?(_model, nil), do: true

  defp same_limit?(one, other) do
    {one, other} = {String.downcase(one), String.downcase(other)}
    String.contains?(one, other) or String.contains?(other, one)
  end

  # Whether an error's text names the model: one of the words of the
  # model's name that are not the harness's own, such as "opus" in
  # "claude-opus-4-7".
  defp names?(text, model, harness) when is_binary(text) and is_binary(model) do
    words = &(&1 |> String.downcase() |> String.split(~r/[^a-z]+/, trim: true))
    said = words.(text)
    Enum.any?(words.(model) -- words.(harness), &(String.length(&1) > 3 and &1 in said))
  end

  defp names?(_text, _model, _harness), do: false

  defp with_margin(at), do: DateTime.add(at, setting(:margin), :millisecond)

  defp later(now, setting), do: DateTime.add(now, setting(setting), :millisecond)

  @impl true
  def init(nil) do
    tick()
    {:ok, nil}
  end

  @impl true
  def handle_cast(:run, state) do
    safely(&run/0)
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    safely(&run/0)
    tick()
    {:noreply, state}
  end

  defp tick do
    if every = setting(:tick), do: Process.send_after(self(), :tick, every)
  end

  # The next pass picks up whatever this one missed, and what goes wrong
  # for one harness leaves the others their pass. The test sandbox's
  # ownership error, which only the tests raise between one test and the
  # next, stays out of their output.
  defp safely(fun) do
    fun.()
  rescue
    error in DBConnection.OwnershipError ->
      Logger.debug("Limit resets: " <> Failure.describe(:error, error, __STACKTRACE__))

    error ->
      Logger.warning("Limit resets: " <> Failure.describe(:error, error, __STACKTRACE__))
  catch
    :exit, reason ->
      Logger.warning("Limit resets: " <> Failure.describe(:exit, reason, __STACKTRACE__))
  end
end
