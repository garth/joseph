defmodule Joseph.Widgets.Stale do
  @moduledoc """
  Tells Joseph when a widget's data has gone stale: the `widget_stale`
  report.

  A widget with `stale_after` is stale once its data is older than that
  (`Joseph.Widgets.Widget.stale?/2`). That begins a stale episode, which
  lasts until new data arrives, and Joseph gets one report for it, naming
  the widget, when its data last came and from whom, what feeds it
  (`fed_by`, where the widget has one) and its notes, so that it can find
  out why the feeder has stopped. A widget that has never had data is
  not stale.

  An episode is known by the time of the data it began with
  (`updated_at`), which is kept as the preference `widgets.stale:<id>`
  once the report is queued, so a restart sends it again neither for the
  same episode nor for one already reported. New data ends the episode,
  and the check after that takes the preference away; if the new data
  goes stale too, that is a new episode with a time of its own. The
  report's idempotency key is the widget and that time as well. While
  Joseph has no open session nothing is sent or kept, and the episode is
  reported when there is one.

  `check/1` does the work. The process here runs it every
  `config :joseph, :widget_stale_check` milliseconds (a minute; `nil`,
  as in tests, leaves the process out), and first writes `WIDGETS.md`
  again if an earlier write had to leave widgets as they were in it
  (`Joseph.Widgets.retry_index/0`).
  """

  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Widgets
  alias Joseph.Widgets.Widget

  @prefix "widgets.stale:"
  @max_notes 2_000

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :check, every)
    {:ok, every}
  end

  @impl true
  def handle_info(:check, every) do
    try do
      Widgets.retry_index()
    rescue
      error ->
        Logger.error(
          "Writing the widgets' index failed: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
        )
    end

    try do
      check()
    rescue
      error ->
        Logger.error(
          "Checking widgets for stale data failed: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
        )
    end

    Process.send_after(self(), :check, every)
    {:noreply, every}
  end

  @doc """
  Looks at every widget at `now`, reports each stale episode not yet
  reported, and forgets the episodes that have ended. Returns the ids of
  the widgets it reported.
  """
  def check(now \\ DateTime.utc_now()) do
    reported = reported()
    widgets = Enum.filter(Widgets.list(), & &1.spec)
    stale = Enum.filter(widgets, &Widget.stale?(&1, now))

    sent =
      for widget <- stale,
          episode = episode(widget),
          reported[widget.id] != episode,
          :ok <- [report(widget, episode, now)] do
        put(widget.id, episode)
        widget.id
      end

    # An episode ends with new data or when the widget goes. One that is
    # still stale keeps its mark, which the loop above has replaced if
    # new data went stale again.
    stale_now = Map.new(stale, &{&1.id, true})

    for {id, _episode} <- reported, not Map.has_key?(stale_now, id), do: forget(id)

    sent
  end

  defp episode(%Widget{updated_at: at}), do: DateTime.to_iso8601(at)

  defp report(widget, episode, now) do
    with %Session{} = joseph <- Sessions.coordinator(),
         false <- Session.closed?(joseph),
         {:ok, _input} <-
           Sessions.send_input(joseph.id, %{
             body: Jason.encode!(payload(widget, now), pretty: true),
             sender: "widget/" <> widget.id,
             idempotency_key: "widget_stale:#{widget.id}:#{episode}"
           }) do
      :ok
    else
      _ -> :not_sent
    end
  end

  @doc "The report Joseph is sent for a stale widget at `now`."
  def payload(%Widget{} = widget, now) do
    notes = widget.notes |> to_string() |> Joseph.Secrets.masked() |> String.slice(0, @max_notes)

    %{
      type: "widget_stale",
      widget: %{id: widget.id, title: widget.spec["title"]},
      payload: %{
        stale_after: widget.spec["stale_after"],
        updated_at: episode(widget),
        updated_by: widget.updated_by,
        stale_for_seconds: DateTime.diff(now, widget.updated_at),
        fed_by: fed_by(widget),
        notes: if(notes == "", do: nil, else: notes),
        message:
          "This widget's data is older than its stale_after, so the user sees it as stale. " <>
            "Find out why it has not been updated: look at what feeds it (fed_by, the notes, " <>
            "list_schedules and that schedule's last task) and put it right if you can. Tell " <>
            "the user only if they need to act or the widget can no longer be kept up to " <>
            "date. This is the only report until new data arrives."
      }
    }
  end

  # The schedule that feeds the widget: `fed_by` in widget.md's front
  # matter, which only Joseph sets. Older widgets have none, and their
  # notes say where the data comes from.
  defp fed_by(%Widget{fed_by: fed_by}), do: fed_by

  defp reported do
    Repo.all(
      from p in Preference,
        where: like(p.key, ^(@prefix <> "%")),
        select: {p.key, p.value}
    )
    |> Map.new(fn {key, value} -> {String.replace_prefix(key, @prefix, ""), value} end)
  end

  defp put(id, episode) do
    Repo.insert!(%Preference{key: @prefix <> id, value: episode},
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: :key
    )
  end

  defp forget(id), do: Repo.delete_all(from p in Preference, where: p.key == ^(@prefix <> id))
end
