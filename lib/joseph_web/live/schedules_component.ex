defmodule JosephWeb.SchedulesComponent do
  @moduledoc """
  The schedules overlay: every schedule (`Joseph.Schedules.overview/1`)
  with when it fires in words (`JosephWeb.ScheduleWords`), its time zone,
  when it fires next and fired last, whether it is paused, why it cannot
  run if it cannot, and a button to pause or resume it.

  It is `JosephWeb.OverlayComponents.overlay/1`, the same as the other
  overlays', except that its header button is the next-schedule button
  (`JosephWeb.NextScheduleComponent`, `#nav-schedules`), which shows the
  schedule that fires next with its countdown. That button and the
  phone menu's Schedules item send `open` and `close` here, and the
  overlay tells the button whether it is open (`overlay_open`), so the
  button's `aria-expanded` is right.

  Moving a schedule to another time zone or lane, and reading its whole
  prompt, are on the Schedules page (`JosephWeb.SchedulesLive`), where
  the zone picker searches every zone; each row links there. Times are
  instants in UTC that the browser shows in its own zone (`LocalTime`),
  with the time on the schedule's own clock beside them when its zone is
  not the browser's.

  The list is read when the overlay opens, after a pause or resume, and
  whenever the next-schedule button hears that a firing changed
  (`:schedule_runs_changed`, passed on as `refresh`). `on_mount/4`, in
  the `:device` live_session, passes the device's time zone and opens the
  overlay when the address has `schedules=1`.
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 2]

  alias Joseph.Schedules
  alias Joseph.Schedules.{Scheduler, Zone}
  alias JosephWeb.{NextScheduleComponent, ScheduleWords}

  @id "schedules-menu"

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      zone =
        case socket.assigns[:current_device] do
          %{time_zone: zone} when is_binary(zone) -> zone
          _none -> nil
        end

      send_update(__MODULE__,
        id: @id,
        zone: zone,
        open: params["schedules"] in ["1", "open", "true"]
      )
    end

    {:cont, socket}
  end

  @impl true
  def mount(socket) do
    {:ok, assign(socket, open: false, zone: nil, entries: [], problems: [], status: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :refresh]))

    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open -> open(socket)
        assigns[:refresh] && socket.assigns.open -> load(socket)
        true -> socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("pause", %{"id" => id, "paused" => paused}, socket) do
    paused = paused == "true"

    status =
      case Schedules.set(id, "paused", paused) do
        {:ok, _schedule} ->
          Scheduler.plan()
          if paused, do: "#{id} is paused.", else: "#{id} runs again."

        {:error, :not_found} ->
          "#{id} is no longer there."

        {:error, _reason} ->
          "#{id} could not be changed: its file could not be written."
      end

    {:noreply, socket |> load() |> assign(:status, status)}
  end

  defp open(socket) do
    tell_button(socket, true)
    socket |> assign(open: true, status: nil) |> load()
  end

  defp close(socket) do
    if socket.assigns.open, do: tell_button(socket, false)
    assign(socket, open: false, entries: [], problems: [], status: nil)
  end

  # The header's button, drawn by another component, says whether the
  # overlay is open.
  defp tell_button(socket, open) do
    if connected?(socket),
      do: send_update(NextScheduleComponent, id: NextScheduleComponent.id(), overlay_open: open)
  end

  defp load(socket) do
    entries =
      for entry <- Schedules.overview() do
        Map.put(entry, :zone, Schedules.zone(entry.schedule))
      end

    assign(socket, entries: entries, problems: Enum.sort(Schedules.problems()))
  end

  @doc "An instant as the clock shows it in a schedule's own zone: \"Mon 14 Dec 07:30 GMT there\"."
  def there(at, zone) do
    Calendar.strftime(Zone.local(at, zone), "%a %-d %b %H:%M %Z") <> " there"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself)}>
      <.overlay
        name="schedules"
        open={@open}
        target={@myself}
        title="Schedules"
        icon="hero-clock"
        close_label="Close schedules"
        panel_class="schedules-panel"
        toggle={false}
        anchor="nav-schedules"
      >
        <:summary>
          {count_label(@entries)}<span :if={@zone}>, times in {@zone}</span>
        </:summary>

        <div class="space-y-2">
          <p id="schedules-status" role="status" class="px-1 text-xs text-ink-muted empty:hidden">
            {@status}
          </p>

          <p
            :if={@entries == []}
            id="schedules-none"
            class="overlay-row glass-solid text-sm text-ink-muted"
          >
            There are no schedules. Ask Joseph for one, such as "check the build every weekday at 07:30".
          </p>

          <ul :if={@entries != []} id="schedules-list" class="space-y-2">
            <.row :for={entry <- @entries} entry={entry} zone={@zone} target={@myself} />
          </ul>

          <p
            :if={@problems != []}
            id="schedules-problems"
            class="overlay-row glass-solid text-sm text-error"
          >
            {files_label(length(@problems))} in the schedules folder cannot be used: {@problems
            |> Enum.map(&elem(&1, 0))
            |> Enum.join(", ")}. The Schedules page says why.
          </p>

          <div class="flex justify-end px-1 pt-1">
            <.link
              navigate={~p"/schedules"}
              id="schedules-page"
              class="glass-btn min-h-9 gap-1.5 text-xs"
            >
              <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
              Open the Schedules page
            </.link>
          </div>
        </div>
      </.overlay>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :zone, :string, default: nil, doc: "the browser's time zone"
  attr :target, :any, required: true

  defp row(assigns) do
    assigns = assign(assigns, :id, "schedules-item-#{assigns.entry.schedule.id}")

    ~H"""
    <li id={@id} class="overlay-row glass-solid">
      <div class="flex items-start gap-3">
        <div class="min-w-0 flex-1">
          <p class="flex flex-wrap items-center gap-2 text-sm font-semibold">
            <.link
              navigate={"/schedules#schedule-" <> @entry.schedule.id}
              id={"#{@id}-name"}
              class="min-w-0 text-ink underline-offset-2 [overflow-wrap:anywhere] hover:underline"
            >
              {@entry.schedule.id}
            </.link>
            <span
              :if={@entry.schedule.paused}
              id={"#{@id}-paused"}
              data-tone="warning"
              class="glass-chip"
            >
              paused
            </span>
            <span :if={@entry.problem} id={"#{@id}-invalid"} data-tone="danger" class="glass-chip">
              cannot run
            </span>
          </p>
          <p class="mt-0.5 text-xs text-ink-muted">
            <%= if ScheduleWords.described?(@entry.schedule) do %>
              <span id={"#{@id}-when"} title={ScheduleWords.raw(@entry.schedule)} class="text-ink">
                {ScheduleWords.describe(@entry.schedule)}
              </span>
            <% else %>
              <code id={"#{@id}-when"} class="rounded-md bg-well px-1 py-0.5 text-ink">
                {ScheduleWords.raw(@entry.schedule)}
              </code>
            <% end %>
            <span :if={@entry.zone} id={"#{@id}-zone"}>
              in <span class="font-semibold text-ink">{@entry.zone}</span>
            </span>
            <span :if={!@entry.zone}>· not by the clock</span>
          </p>
        </div>
        <button
          type="button"
          id={"#{@id}-pause"}
          phx-click={
            JS.push("pause",
              value: %{id: @entry.schedule.id, paused: to_string(!@entry.schedule.paused)},
              target: @target
            )
          }
          aria-label={"#{if @entry.schedule.paused, do: "Resume", else: "Pause"} #{@entry.schedule.id}"}
          class="glass-btn min-h-9 shrink-0 gap-1.5 text-xs"
        >
          <.icon
            name={if @entry.schedule.paused, do: "hero-play-mini", else: "hero-pause-mini"}
            class="size-4"
          />
          {if @entry.schedule.paused, do: "Resume", else: "Pause"}
        </button>
      </div>

      <dl class="mt-2 grid grid-cols-[auto_1fr] gap-x-3 gap-y-0.5 text-xs">
        <dt class="text-ink-muted">Next</dt>
        <dd id={"#{@id}-next"}>
          <%= if @entry.next_run_at do %>
            <.clock id={"#{@id}-next-at"} at={@entry.next_run_at} full={false} class="text-ink" />
            <span
              :if={@entry.zone && @entry.zone != @zone}
              id={"#{@id}-next-there"}
              class="text-ink-muted"
            >
              · {there(@entry.next_run_at, @entry.zone)}
            </span>
          <% else %>
            <span class="text-ink-muted">
              {if @entry.schedule.paused, do: "not while paused", else: "never again"}
            </span>
          <% end %>
        </dd>
        <dt class="text-ink-muted">Last</dt>
        <dd id={"#{@id}-last"}>
          <%= if @entry.last_run_at do %>
            <.clock id={"#{@id}-last-at"} at={@entry.last_run_at} class="text-ink" />
            <span :if={@entry.zone && @entry.zone != @zone} class="text-ink-muted">
              · {there(@entry.last_run_at, @entry.zone)}
            </span>
            <span :if={@entry.last_outcome} class="text-ink-muted">· {@entry.last_outcome}</span>
          <% else %>
            <span class="text-ink-muted">not yet</span>
          <% end %>
        </dd>
      </dl>

      <p
        :if={@entry.problem}
        id={"#{@id}-problem"}
        class="mt-2 rounded-lg bg-error/10 px-2.5 py-1.5 text-xs text-error ring-1 ring-error/25"
      >
        Each run will fail as things stand: {@entry.problem}.
      </p>
    </li>
    """
  end

  defp count_label([]), do: "No schedules"

  defp count_label(entries) do
    paused = Enum.count(entries, & &1.schedule.paused)
    total = if length(entries) == 1, do: "1 schedule", else: "#{length(entries)} schedules"
    if paused > 0, do: "#{total}, #{paused} paused", else: total
  end

  defp files_label(1), do: "1 file"
  defp files_label(n), do: "#{n} files"
end
