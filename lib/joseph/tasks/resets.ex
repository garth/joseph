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
  that harness is let go only once the turn of the last is over, so that
  they do not use up the new window together.

  Everything is read from the database, so a restart loses nothing. The
  process runs a pass every `config :joseph, :limit_resume, tick:`
  milliseconds (a minute; `nil`, as in tests, means only when asked) and
  when `kick/0` is called. The changes to a session are made in its own
  process (`Joseph.Sessions.limit_wait/2`).
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Joseph.Failure
  alias Joseph.Repo
  alias Joseph.Schedules.Zone
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Usage

  @defaults [
    margin: :timer.minutes(3),
    unknown_pause: :timer.minutes(15),
    tick: :timer.minutes(1)
  ]
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  # No limit takes longer than this to reset, in seconds.
  @furthest 8 * 86_400

  # "resets 9pm (America/New_York)" and "resets Dec 13, 9:30pm (Europe/Vienna)".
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
  server does not go by.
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
      # A day that has just passed would otherwise be taken for next year's.
      days
      |> Enum.flat_map(&Zone.instants(NaiveDateTime.new!(&1, time), zone))
      |> Enum.find(&(DateTime.compare(&1, now) == :gt and DateTime.diff(&1, now) <= @furthest))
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
  figures or because another task of the harness waits, or `:now`.
  """
  def start_after(harness, model, now \\ DateTime.utc_now()) do
    others =
      Repo.one(
        from s in Session,
          where: s.wait_for == ^harness,
          select: {count(s.id), max(s.wait_until)}
      )

    case {Usage.full_until(harness, model, now), others} do
      {%DateTime{} = full, _others} ->
        {:ok, with_margin(full)}

      {nil, {0, _until}} ->
        :now

      {nil, {_count, until}} ->
        {:ok, until || DateTime.add(now, setting(:unknown_pause), :millisecond)}
    end
  end

  @doc "Makes one pass over the tasks that wait, as at `now`."
  def run(now \\ DateTime.utc_now()) do
    from(s in Session,
      where: not is_nil(s.wait_for) and s.status in ["queued", "idle"],
      order_by: [desc: s.priority, asc: s.created_at, asc: s.id]
    )
    |> Repo.all()
    |> Enum.group_by(& &1.wait_for)
    |> Enum.each(fn {harness, tasks} -> pass(harness, tasks, now) end)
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
          nil -> {DateTime.add(now, setting(:unknown_pause), :millisecond), "assumed"}
          full -> {with_margin(full), "usage"}
        end

      Sessions.limit_wait(task.id, {:until, at, basis})
    end

    Enum.reduce(due, resumed_in_turn?(harness), fn task, busy? ->
      case Usage.full_until(harness, model(task), now) do
        nil when busy? ->
          true

        nil ->
          Sessions.limit_wait(task.id, :resume)
          true

        full ->
          Sessions.limit_wait(task.id, {:until, with_margin(full), "usage"})
          busy?
      end
    end)
  end

  defp model(task), do: task.model_in_use || task.model

  defp with_margin(at), do: DateTime.add(at, setting(:margin), :millisecond)

  # Whether a task of the harness that was let go is still in the turn
  # that began with it.
  defp resumed_in_turn?(harness) do
    from(s in Session,
      where: s.harness == ^harness and s.status in ["starting", "running"],
      select: s.id
    )
    |> Repo.all()
    |> Enum.any?(fn id ->
      resumed =
        Repo.one(
          from e in Event,
            where: e.session_id == ^id and e.type == "limit_resumed",
            select: max(e.seq)
        )

      resumed != nil and
        not Repo.exists?(
          from e in Event,
            where: e.session_id == ^id and e.seq > ^resumed and e.type == "status_changed",
            where: fragment("json_extract(?, '$.to')", e.payload) in ["idle", "waiting_input"]
        )
    end)
  end

  @impl true
  def init(nil) do
    tick()
    {:ok, nil}
  end

  @impl true
  def handle_cast(:run, state) do
    safely()
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    safely()
    tick()
    {:noreply, state}
  end

  defp tick do
    if every = setting(:tick), do: Process.send_after(self(), :tick, every)
  end

  # The next pass picks up whatever this one missed. The test sandbox's
  # ownership error, which only the tests raise between one test and the
  # next, stays out of their output.
  defp safely do
    run()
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
