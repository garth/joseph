defmodule JosephWeb.SchedulesLive do
  @moduledoc """
  The schedules: when each fires, in words (`JosephWeb.ScheduleWords`)
  with the expression from its file below them, when it fires next and
  fired last, the time zone it keeps, and buttons to pause it or move it
  to another zone.

  Times are instants in UTC on the server, and the browser shows them in
  its own zone (the `LocalTime` hook). A schedule that names times on the
  clock has a zone of its own, which is always named. When that is not
  the zone this browser reported, the time as the clock shows it there is
  given beside the browser's.
  """

  use JosephWeb, :live_view

  alias Joseph.Schedules
  alias Joseph.Schedules.{Schedule, Scheduler, Zone}
  alias JosephWeb.ScheduleWords

  @refresh :timer.seconds(30)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Schedules.subscribe()
      Process.send_after(self(), :refresh, @refresh)
    end

    {:ok,
     socket
     |> assign(:page_title, "Schedules")
     |> assign(:zone_choices, Zone.choices())
     |> load()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-2xl space-y-6">
        <div>
          <h1 class="text-lg font-semibold tracking-tight">Schedules</h1>
          <p id="viewer-zone" class="mt-1 text-sm text-base-content/70">
            <%= if @viewer_zone do %>
              Times are shown in this browser's time zone, <span class="font-medium">{@viewer_zone}</span>.
            <% else %>
              Times are shown in this browser's time zone.
            <% end %>
            A schedule keeps the zone it was made in, and does not move when you open Joseph somewhere else.
          </p>
        </div>

        <ul id="schedules" phx-update="stream" class="space-y-3">
          <li
            id="schedules-empty"
            class="hidden rounded-xl bg-base-100 p-5 text-sm text-base-content/70 ring-1 ring-base-300 only:block"
          >
            There are no schedules. Ask Joseph for one, such as "check the build every weekday at 07:30".
          </li>
          <li
            :for={{dom_id, entry} <- @streams.schedules}
            id={dom_id}
            class="rounded-xl bg-base-100 p-5 ring-1 ring-base-300 transition hover:ring-base-content/20"
          >
            <div class="flex items-start gap-3">
              <div class="min-w-0 flex-1">
                <p class="flex flex-wrap items-center gap-2 font-medium">
                  <span class="truncate">{entry.schedule.id}</span>
                  <span
                    :if={entry.schedule.paused}
                    id={"#{dom_id}-paused"}
                    class="rounded-full bg-warning/15 px-2 py-0.5 text-xs font-normal text-warning"
                  >
                    paused
                  </span>
                  <span
                    :if={entry.problem}
                    id={"#{dom_id}-invalid"}
                    class="rounded-full bg-error/15 px-2 py-0.5 text-xs font-normal text-error"
                  >
                    cannot run
                  </span>
                </p>
                <p class="mt-0.5 text-sm text-base-content/70">
                  <%= if ScheduleWords.described?(entry.schedule) do %>
                    <span
                      id={"#{dom_id}-when"}
                      title={ScheduleWords.raw(entry.schedule)}
                      class="text-base-content"
                    >
                      {ScheduleWords.describe(entry.schedule)}
                    </span>
                  <% else %>
                    <code id={"#{dom_id}-when"} class="rounded bg-base-200 px-1 py-0.5 text-xs">
                      {ScheduleWords.raw(entry.schedule)}
                    </code>
                  <% end %>
                  <span :if={entry.zone} id={"#{dom_id}-zone"} class="ml-1">
                    in <span class="font-medium text-base-content">{entry.zone}</span>
                  </span>
                  <span :if={!entry.zone} class="ml-1">
                    no time zone: it does not go by the clock
                  </span>
                </p>
                <p
                  :if={ScheduleWords.described?(entry.schedule)}
                  id={"#{dom_id}-raw"}
                  class="mt-0.5 font-mono text-xs text-base-content/50"
                >
                  {ScheduleWords.raw(entry.schedule)}
                </p>
              </div>
              <.action
                id={"#{dom_id}-pause"}
                phx-click="pause"
                phx-value-id={entry.schedule.id}
                phx-value-paused={to_string(!entry.schedule.paused)}
              >
                {if entry.schedule.paused, do: "Resume", else: "Pause"}
              </.action>
            </div>

            <dl class="mt-3 grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 text-sm">
              <dt class="text-base-content/60">Next</dt>
              <dd id={"#{dom_id}-next"}>
                <%= if entry.next_run_at do %>
                  <.clock id={"#{dom_id}-next-at"} at={entry.next_run_at} />
                  <span
                    :if={entry.zone && entry.zone != @viewer_zone}
                    id={"#{dom_id}-next-there"}
                    class="text-base-content/60"
                  >
                    · {there(entry.next_run_at, entry.zone)}
                  </span>
                <% else %>
                  <span class="text-base-content/60">
                    {if entry.schedule.paused, do: "not while paused", else: "never again"}
                  </span>
                <% end %>
              </dd>
              <dt class="text-base-content/60">Last</dt>
              <dd id={"#{dom_id}-last"}>
                <%= if entry.last_run_at do %>
                  <.clock id={"#{dom_id}-last-at"} at={entry.last_run_at} />
                  <span
                    :if={entry.zone && entry.zone != @viewer_zone}
                    class="text-base-content/60"
                  >
                    · {there(entry.last_run_at, entry.zone)}
                  </span>
                  <span :if={entry.last_outcome} class="text-base-content/60">
                    · {entry.last_outcome}
                  </span>
                <% else %>
                  <span class="text-base-content/60">not yet</span>
                <% end %>
              </dd>
              <dt :if={entry.repo} class="text-base-content/60">Works in</dt>
              <dd :if={entry.repo} id={"#{dom_id}-workspace"}>
                <span class="font-medium">{entry.repo}</span>
                <span class="text-base-content/60">· {lane(entry)}</span>
              </dd>
              <dt :if={entry.schedule.action == "new-session"} class="text-base-content/60">
                Runs with
              </dt>
              <dd :if={entry.schedule.action == "new-session"} id={"#{dom_id}-settings"}>
                <span :if={entry.schedule.harness} class="font-medium">
                  {entry.schedule.harness} ·
                </span>
                <span id={"#{dom_id}-model"}>{setting("model", entry.schedule.model)}</span>
                · <span id={"#{dom_id}-effort"}>{setting("effort", entry.schedule.effort)}</span>
              </dd>
            </dl>

            <p
              :if={entry.problem}
              id={"#{dom_id}-problem"}
              class="mt-3 rounded-lg bg-error/10 px-3 py-2 text-sm text-error"
            >
              Each run will fail as things stand: {entry.problem}.
            </p>

            <p class="mt-3 line-clamp-3 whitespace-pre-line text-sm text-base-content/80">
              {entry.schedule.prompt}
            </p>

            <.form
              :if={entry.lane_form}
              for={entry.lane_form}
              id={"#{dom_id}-lane-form"}
              phx-submit="set_lane"
              class="mt-4 flex flex-wrap items-end gap-2 border-t border-base-300 pt-3"
            >
              <input type="hidden" name={entry.lane_form[:id].name} value={entry.schedule.id} />
              <div class="min-w-0 flex-[1_1_16rem]">
                <label for={"#{dom_id}-lane-input"} class="block text-xs text-base-content/60">
                  Lane
                </label>
                <select
                  id={"#{dom_id}-lane-input"}
                  name={entry.lane_form[:lane].name}
                  class="mt-1 min-h-11 w-full sm:min-h-0 rounded-lg bg-base-200 px-3 py-2 text-base outline-none ring-1 ring-base-300 transition focus:bg-base-100 focus:ring-primary sm:text-sm"
                >
                  <option
                    :for={{label, value} <- lanes()}
                    value={value}
                    selected={value == entry.lane_form[:lane].value}
                  >
                    {label}
                  </option>
                </select>
              </div>
              <.action id={"#{dom_id}-lane-save"} type="submit" class="min-h-11 sm:min-h-0">
                Change lane
              </.action>
            </.form>

            <.form
              :if={entry.zone}
              for={entry.form}
              id={"#{dom_id}-zone-form"}
              phx-submit="set_zone"
              class="mt-4 flex flex-wrap items-end gap-2 border-t border-base-300 pt-3"
            >
              <input type="hidden" name={entry.form[:id].name} value={entry.schedule.id} />
              <div class="min-w-0 flex-[1_1_16rem]">
                <label for={"#{dom_id}-zone-input"} class="block text-xs text-base-content/60">
                  Time zone
                </label>
                <%!-- A search of the zones in the shared #time-zones list. --%>
                <div
                  id={"#{dom_id}-zone-picker"}
                  phx-hook="ZonePicker"
                  data-zones="time-zones"
                  class="relative mt-1"
                >
                  <input
                    id={"#{dom_id}-zone-input"}
                    name={entry.form[:tz].name}
                    value={entry.form[:tz].value}
                    type="text"
                    role="combobox"
                    aria-autocomplete="list"
                    aria-expanded="false"
                    aria-controls={"#{dom_id}-zone-options"}
                    autocomplete="off"
                    autocapitalize="off"
                    spellcheck="false"
                    placeholder="Search, such as London"
                    class="min-h-11 w-full rounded-lg bg-base-200 px-3 py-2 text-base outline-none ring-1 ring-base-300 transition focus:bg-base-100 focus:ring-primary sm:min-h-0 sm:text-sm"
                  />
                  <div id={"#{dom_id}-zone-popup"} phx-update="ignore" data-zone-options></div>
                </div>
              </div>
              <.action id={"#{dom_id}-zone-save"} type="submit" class="min-h-11 sm:min-h-0">
                Change zone
              </.action>
              <.action
                :if={@viewer_zone && @viewer_zone != entry.zone}
                id={"#{dom_id}-zone-mine"}
                type="button"
                class="min-h-11 sm:min-h-0"
                phx-click="set_zone"
                phx-value-id={entry.schedule.id}
                phx-value-tz={@viewer_zone}
                data-confirm={"Move #{entry.schedule.id} to #{@viewer_zone}? It will fire at the same times on the clock, there."}
              >
                Use this browser's
              </.action>
            </.form>
          </li>
        </ul>

        <%!-- Every zone the server takes, once for the page: the zone pickers search it. --%>
        <datalist id="time-zones">
          <option :for={{name, offset} <- @zone_choices} value={name} label={offset} />
        </datalist>

        <section
          :if={@problems != []}
          id="schedule-problems"
          class="rounded-xl bg-error/10 p-5 text-sm ring-1 ring-error/30"
        >
          <h2 class="font-semibold text-error">Files that are not in use</h2>
          <ul class="mt-2 space-y-2">
            <li :for={{file, reasons} <- @problems} id={"problem-#{file}"}>
              <code class="rounded bg-base-100 px-1 py-0.5 text-xs">{file}</code>
              <span class="text-base-content/80">{Enum.join(reasons, "; ")}</span>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("pause", %{"id" => id, "paused" => paused}, socket) do
    case Schedules.set(id, "paused", paused == "true") do
      {:ok, _schedule} -> {:noreply, socket |> planned() |> load()}
      {:error, reason} -> {:noreply, socket |> put_flash(:error, refusal(reason)) |> load()}
    end
  end

  # From the form, or from the button that offers this browser's zone.
  def handle_event("set_zone", params, socket) do
    %{"id" => id, "tz" => zone} = Map.get(params, "zone", params)
    zone = String.trim(zone)

    cond do
      not Zone.valid?(zone) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "#{zone} is not a time zone. Names look like Europe/London or America/Toronto."
         )}

      true ->
        case Schedules.set(id, "tz", zone) do
          {:ok, _schedule} ->
            {:noreply,
             socket |> put_flash(:info, "#{id} is now in #{zone}.") |> planned() |> load()}

          {:error, reason} ->
            {:noreply, socket |> put_flash(:error, refusal(reason)) |> load()}
        end
    end
  end

  def handle_event("set_lane", %{"lane" => %{"id" => id, "lane" => lane}}, socket)
      when lane in ["", "branch", "direct"] do
    case Schedules.set(id, "lane", if(lane == "", do: nil, else: lane)) do
      {:ok, _schedule} ->
        said = if lane == "", do: "its repository's usual lane", else: "the #{lane} lane"
        {:noreply, socket |> put_flash(:info, "#{id} now takes #{said}.") |> planned() |> load()}

      {:error, {:invalid_schedule, problems}} ->
        {:noreply,
         socket
         |> put_flash(:error, "The lane was not changed: " <> Enum.join(problems, "; "))
         |> load()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, refusal(reason)) |> load()}
    end
  end

  @impl true
  def handle_info({:schedules_changed, _changes}, socket), do: {:noreply, load(socket)}

  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh)
    {:noreply, load(socket)}
  end

  # Gives the changed schedule its next firing now, not at the next tick.
  defp planned(socket) do
    Scheduler.plan()
    socket
  end

  defp load(socket) do
    entries =
      for entry <- Schedules.overview() do
        zone = Schedules.zone(entry.schedule)

        Map.merge(entry, %{
          zone: zone,
          form: to_form(%{"id" => entry.schedule.id, "tz" => zone}, as: "zone")
        })
        |> Map.merge(repo(entry.schedule))
      end

    socket
    |> assign(:viewer_zone, socket.assigns.current_device.time_zone)
    |> assign(:problems, Enum.sort(Schedules.problems()))
    |> stream(:schedules, entries, reset: true, dom_id: &"schedule-#{&1.schedule.id}")
  end

  # The repository a schedule's tasks work in, its git mode and the lane
  # the schedule names. The lane can be changed where there is a choice,
  # which is in a repository of mode mixed, and where the schedule names
  # one, so that a lane the mode has since closed can be taken off.
  defp repo(%Schedule{id: id, workspace: %{type: "repo", repo: repo} = spec}) do
    mode = Joseph.Workspaces.repo_path(repo) && Joseph.Workspaces.repo_mode(repo)
    lane = spec[:lane]

    form =
      if mode == "mixed" or lane != nil,
        do: to_form(%{"id" => id, "lane" => lane || ""}, as: "lane")

    %{repo: repo, mode: mode, lane: lane, lane_form: form}
  end

  defp repo(%Schedule{}), do: %{repo: nil, mode: nil, lane: nil, lane_form: nil}

  # A schedule's model or effort as its tasks are started with it.
  defp setting(what, nil), do: "the configured #{what}"

  defp setting(what, value),
    do: if(value == "default", do: "the harness's #{what}", else: "#{what} #{value}")

  defp lanes do
    [
      {"The repository's usual lane", ""},
      {"Branch: a branch and a pull request for each run", "branch"},
      {"Direct: straight to the default branch", "direct"}
    ]
  end

  defp lane(%{lane: lane}) when lane != nil, do: "#{lane} lane"
  defp lane(%{mode: "direct"}), do: "direct lane, as the repository's mode has it"
  defp lane(%{mode: nil}), do: "a repository that is not listed"
  defp lane(%{mode: _branch_or_mixed}), do: "branch lane, as the repository's mode has it"

  # An instant as the clock shows it in the schedule's own zone.
  defp there(at, zone) do
    Calendar.strftime(Zone.local(at, zone), "%a %-d %b %H:%M %Z") <> " there"
  end

  defp refusal(:not_found), do: "That schedule is no longer there."

  defp refusal({:invalid_schedule, problems}),
    do: "The file is not a schedule: " <> Enum.join(problems, "; ")

  defp refusal(_other), do: "The schedule's file could not be written."
end
