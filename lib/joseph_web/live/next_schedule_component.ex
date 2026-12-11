defmodule JosephWeb.NextScheduleComponent do
  @moduledoc """
  The schedules link in the header, with the schedule that fires next
  beside the clock: its name on top and how long until it runs below
  ("in 35 min"). Icon and text are one link, and below the `sm` width
  only the icon shows. With no firing to come the link is the icon alone.

  `JosephWeb.Layouts.app/1` renders it, so every page has it without
  passing anything in. The component reads `Joseph.Schedules.next/1`
  when it mounts and again each time the countdown's words would change,
  which it asks for itself with `send_update_after/4`. Changes to the
  schedules come through `on_mount/4`, which is in the `:device`
  live_session: it subscribes the page to `Joseph.Schedules.subscribe_runs/0`
  and hands each message on to the component, along with the device's
  time zone for the run's local time in the tooltip.
  """

  use JosephWeb, :live_component

  alias Joseph.Schedules
  alias Joseph.Schedules.Zone

  @id "next-schedule"

  # How often to look again when nothing is due to change sooner, and
  # while a firing is due but has not yet happened.
  @idle_check :timer.minutes(1)
  @due_check :timer.seconds(5)

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc """
  `on_mount` for the pages of a logged-in device: passes schedule changes
  and the device's time zone to the component.
  """
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      Schedules.subscribe_runs()

      case socket.assigns[:current_device] do
        %{time_zone: zone} when is_binary(zone) -> send_update(__MODULE__, id: @id, zone: zone)
        _none -> :ok
      end

      {:cont, attach_hook(socket, :next_schedule, :handle_info, &changed/2)}
    else
      {:cont, socket}
    end
  end

  defp changed(:schedule_runs_changed, socket) do
    send_update(__MODULE__, id: @id, refresh: true)
    {:halt, socket}
  end

  defp changed(_message, socket), do: {:cont, socket}

  @impl true
  def mount(socket) do
    {:ok, assign(socket, zone: nil, next: nil, now: DateTime.utc_now(), timer: nil)}
  end

  @impl true
  def update(assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :id)
    reload? = first? or Map.has_key?(assigns, :refresh) or Map.has_key?(assigns, :tick)

    socket =
      socket
      |> assign(Map.drop(assigns, [:refresh, :tick]))
      |> then(&if(reload?, do: load(&1), else: &1))

    {:ok, socket}
  end

  defp load(socket) do
    now = DateTime.utc_now()
    socket = assign(socket, next: Schedules.next(now), now: now)

    if connected?(socket) do
      if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
      delay = recheck_in(socket.assigns.next, now)
      assign(socket, :timer, send_update_after(self(), __MODULE__, %{id: @id, tick: true}, delay))
    else
      socket
    end
  end

  # Milliseconds until the countdown's words change: the minutes are
  # rounded up, so they drop by one each time a whole minute is left.
  defp recheck_in(nil, _now), do: @idle_check

  defp recheck_in(%{next_run_at: at}, now) do
    case DateTime.diff(at, now, :millisecond) do
      left when left <= 0 -> @due_check
      left -> min(rem(left, 60_000), @idle_check) |> max(1) |> Kernel.+(50)
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :label, labels(assigns.next, assigns.now, assigns.zone))

    # A stateful component needs a tag of its own at its root, and the
    # link is a function component, so it sits in a box the layout ignores.
    ~H"""
    <div id={@id} class="contents">
      <.link
        navigate={~p"/schedules"}
        id="nav-schedules"
        title={@label.title}
        aria-label={@label.aria}
        class={[
          "glass-btn glass-btn-quiet glass-btn-icon",
          @next && "next-run sm:w-auto sm:justify-start sm:gap-2 sm:pr-3.5 sm:pl-2.5"
        ]}
      >
        <.icon name="hero-clock" class="size-5 shrink-0" />
        <span
          :if={@next}
          id="nav-schedules-next"
          class="hidden min-w-0 flex-col items-start gap-0.5 text-left sm:flex"
        >
          <span
            id="nav-schedules-name"
            class="block max-w-40 truncate text-xs leading-tight font-semibold text-ink lg:max-w-56"
          >
            {@next.schedule.id}
          </span>
          <span
            id="nav-schedules-countdown"
            class="block text-[0.6875rem] leading-tight font-medium text-ink-muted tabular-nums"
          >
            {countdown(@next.next_run_at, @now)}
          </span>
        </span>
        <span :if={!@next} class="sr-only">Schedules</span>
      </.link>
    </div>
    """
  end

  defp labels(nil, _now, _zone), do: %{title: "Schedules", aria: nil}

  defp labels(%{schedule: schedule, next_run_at: at}, now, zone) do
    %{
      title: "Schedules\nNext: #{schedule.id}\n#{local_time(at, zone)}",
      aria: "Schedules: next, #{schedule.id} #{spoken(at, now)}"
    }
  end

  @doc """
  The time of `at` on the clock in `zone`, such as "Fri 11 Dec 15:40
  GMT", or in UTC when the zone is not known.
  """
  def local_time(%DateTime{} = at, zone) do
    local = if zone && Zone.valid?(zone), do: Zone.local(at, zone), else: at
    Calendar.strftime(local, "%a %-d %b %H:%M %Z")
  end

  @doc """
  How long from `now` until `at`, short: "in 35 min", "in 2 h 10 min",
  "in 3 days", or "now" once it is due. Minutes are rounded up, so the
  last minute reads "in 1 min" and not "in 0 min".
  """
  def countdown(%DateTime{} = at, %DateTime{} = now) do
    case minutes_left(at, now) do
      0 -> "now"
      minutes when minutes < 60 -> "in #{minutes} min"
      minutes when minutes < 1440 -> "in " <> short_hours(minutes)
      minutes -> "in " <> days(minutes)
    end
  end

  @doc "As `countdown/2`, in whole words for a screen reader: \"in 35 minutes\"."
  def spoken(%DateTime{} = at, %DateTime{} = now) do
    case minutes_left(at, now) do
      0 -> "due now"
      minutes when minutes < 60 -> "in " <> plural(minutes, "minute")
      minutes when minutes < 1440 -> "in " <> spoken_hours(minutes)
      minutes -> "in " <> days(minutes)
    end
  end

  defp minutes_left(at, now) do
    case DateTime.diff(at, now, :second) do
      seconds when seconds <= 0 -> 0
      seconds -> div(seconds + 59, 60)
    end
  end

  defp short_hours(minutes) do
    case {div(minutes, 60), rem(minutes, 60)} do
      {hours, 0} -> "#{hours} h"
      {hours, rest} -> "#{hours} h #{rest} min"
    end
  end

  defp spoken_hours(minutes) do
    case {div(minutes, 60), rem(minutes, 60)} do
      {hours, 0} -> plural(hours, "hour")
      {hours, rest} -> plural(hours, "hour") <> " " <> plural(rest, "minute")
    end
  end

  # To the nearest whole day: 35 hours is a day, 36 is two.
  defp days(minutes), do: plural(div(minutes + 720, 1440), "day")

  defp plural(1, word), do: "1 #{word}"
  defp plural(count, word), do: "#{count} #{word}s"
end
