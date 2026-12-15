defmodule JosephWeb.NextScheduleComponent do
  @moduledoc """
  The schedules button in the header, with the schedule that fires next
  beside the clock: its name on top and how long until it runs below
  ("in 35 min"). Icon and text are one button, which opens and closes the
  schedules overlay (`JosephWeb.SchedulesComponent`); the overlay tells
  it whether it is open (`overlay_open`). With no firing to come the
  link is the icon alone. Below the `sm` width the header leaves it out,
  and the menu has it instead (below).

  `JosephWeb.Layouts.app/1` renders it, so every page has it without
  passing anything in. The component reads `Joseph.Schedules.next/1`
  when it mounts and again each time the countdown's words would change,
  which it asks for itself with `send_update_after/4`. Changes to the
  schedules come through `on_mount/4`, which is in the `:device`
  live_session: it subscribes the page to `Joseph.Schedules.subscribe_runs/0`
  and hands each message on to the component, along with the device's
  time zone for the run's local time in the tooltip.

  The menu that a phone opens from the header (`JosephWeb.Layouts`) has a
  second one, with `variant: :menu` and the id `"menu-next-schedule"`: a
  row of the menu with the same schedule and countdown under its name.
  It is on the page at every width, so it does no work of its own: it
  reads the schedules once when it mounts, and after that takes what the
  header's component read each time it looks again. Only the header's has
  a timer. `on_mount/4` passes the time zone to both and each change to
  the header's.
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [toggle_attrs: 3]

  alias Joseph.Schedules
  alias Joseph.Schedules.Zone

  @id "next-schedule"
  @menu_id "menu-next-schedule"

  # How often to look again when nothing is due to change sooner, and
  # while a firing is due but has not yet happened.
  @idle_check :timer.minutes(1)
  @due_check :timer.seconds(5)

  @doc "The component's id in the header, for `send_update/2`."
  def id, do: @id

  @doc "The id of the one in the phone's menu."
  def menu_id, do: @menu_id

  @doc """
  `on_mount` for the pages of a logged-in device: passes schedule changes
  and the device's time zone to the header's component and the menu's.
  """
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      Schedules.subscribe_runs()

      case socket.assigns[:current_device] do
        %{time_zone: zone} when is_binary(zone) -> update_all(zone: zone)
        _none -> :ok
      end

      {:cont, attach_hook(socket, :next_schedule, :handle_info, &changed/2)}
    else
      {:cont, socket}
    end
  end

  defp changed(:schedule_runs_changed, socket) do
    update_all(refresh: true)
    # The schedules overlay reads the list again if it is open.
    send_update(JosephWeb.SchedulesComponent,
      id: JosephWeb.SchedulesComponent.id(),
      refresh: true
    )

    {:halt, socket}
  end

  defp changed(_message, socket), do: {:cont, socket}

  # A refresh goes to the header's component alone: it reads the schedules
  # and hands what it read to the menu's (see load/1), so one change makes
  # one read, and only the header keeps a timer.
  defp update_all(refresh: true), do: send_update(__MODULE__, id: @id, refresh: true)

  defp update_all(assigns) do
    for id <- [@id, @menu_id], do: send_update(__MODULE__, [id: id] ++ assigns)
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       variant: :header,
       current: false,
       on_choose: nil,
       zone: nil,
       next: nil,
       now: DateTime.utc_now(),
       timer: nil,
       overlay_open: false
     )}
  end

  @impl true
  def update(assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :id)
    reload? = first? or Map.has_key?(assigns, :refresh) or Map.has_key?(assigns, :tick)

    socket =
      socket
      |> assign(Map.drop(assigns, [:refresh, :tick]))
      |> then(&if(reload?, do: load(&1), else: &1))

    # The menu's row reads for itself when it mounts, so only later reads
    # are handed on to it.
    if reload? and not first? and connected?(socket) and socket.assigns.variant == :header do
      send_menu(socket)
    end

    {:ok, socket}
  end

  defp load(socket) do
    now = DateTime.utc_now()
    socket = assign(socket, next: Schedules.next(now), now: now)

    if connected?(socket) and socket.assigns.variant == :header do
      if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
      delay = recheck_in(socket.assigns.next, now)
      tick = %{id: socket.assigns.id, tick: true}
      assign(socket, :timer, send_update_after(self(), __MODULE__, tick, delay))
    else
      socket
    end
  end

  # The menu's row shows what the header read, and does no read or timing
  # of its own after it first mounts.
  defp send_menu(%{assigns: %{next: next, now: now}}) do
    send_update(__MODULE__, id: @menu_id, next: next, now: now)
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
  def render(%{variant: :menu} = assigns) do
    # A row of the phone's menu: the name of the page, and under it the
    # schedule that fires next and when. There are no tooltips on a phone,
    # so the words are all there is; a screen reader hears them in full.
    ~H"""
    <div id={@id} class="contents">
      <button
        type="button"
        id="menu-schedules"
        aria-haspopup="dialog"
        phx-click={
          (@on_choose || %JS{}) |> JS.push("open", target: "#" <> JosephWeb.SchedulesComponent.id())
        }
        class="app-menu-link w-full text-left"
      >
        <.icon name="hero-clock" class="size-5 shrink-0" />
        <span class="flex min-w-0 flex-col gap-0.5">
          <span>Schedules</span>
          <span
            :if={@next}
            id="menu-schedules-next"
            class="flex min-w-0 items-baseline gap-1.5 text-xs font-medium text-ink-muted"
          >
            <span class="sr-only">next,</span>
            <span id="menu-schedules-name" class="truncate font-semibold text-ink">
              {@next.schedule.id}
            </span>
            <span id="menu-schedules-countdown" class="shrink-0 tabular-nums" aria-hidden="true">
              {countdown(@next.next_run_at, @now)}
            </span>
            <span class="sr-only">{spoken(@next.next_run_at, @now)}</span>
          </span>
        </span>
      </button>
    </div>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, :label, labels(assigns.next, assigns.now, assigns.zone))

    # A stateful component needs a tag of its own at its root, and the
    # link is a function component, so it sits in a box the layout ignores.
    ~H"""
    <div id={@id} class="contents">
      <button
        type="button"
        id="nav-schedules"
        title={@label.title}
        aria-label={@label.aria}
        {toggle_attrs("schedules", @overlay_open, "#" <> JosephWeb.SchedulesComponent.id())}
        class={[
          "glass-btn glass-btn-quiet glass-btn-icon hidden sm:inline-flex",
          @next && "next-run sm:w-auto sm:justify-start sm:gap-2 sm:pr-3.5 sm:pl-2.5",
          @overlay_open && "widgets-open"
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
      </button>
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
