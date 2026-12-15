defmodule JosephWeb.SchedulesComponent do
  @moduledoc """
  The schedules overlay. The list has every schedule
  (`Joseph.Schedules.overview/1`) with when it fires in words
  (`JosephWeb.ScheduleWords`), when it fires next and fired last, whether
  it is paused, why it cannot run if it cannot, and a button to pause or
  resume it. Choosing a schedule opens it in the overlay's detail view,
  which adds the expression from its file, what a firing does (the
  workspace with its repository and lane, the harness, model and effort,
  or the session it writes to), how it reports, what it does when a run
  overlaps or is missed, and the whole prompt. The detail view also
  deletes the schedule, after a confirmation (`data-confirm`). Below the
  list are the files in the schedules folder that cannot be used, each
  with why.

  It is `JosephWeb.OverlayComponents.overlay/1`, the same as the other
  overlays', except that its header button is the next-schedule button
  (`JosephWeb.NextScheduleComponent`, `#nav-schedules`), which shows the
  schedule that fires next with its countdown. That button and the
  phone menu's Schedules item send `open` and `close` here, and the
  overlay tells the button whether it is open (`overlay_open`), so the
  button's `aria-expanded` is right.

  The detail view passes `back` to the shell, so Esc, the back button,
  the Android app's Back and a phone's back gesture go to the list.
  Pausing, resuming and deleting say what they did in the overlay's
  status line (`#schedules-status`).

  Times are instants in UTC that the browser shows in its own zone
  (`LocalTime`). A schedule's zone is named only when it is not the
  browser's, and then the time on the schedule's own clock is given
  beside each time. Nothing here changes a zone or a lane: those are
  rare, and the user asks Joseph, who sends the schedule again with
  `create_schedule`.

  The overlay follows changes while it is open: `on_mount/4` attaches
  `JosephWeb.OverlayFeed` to the schedule files' topic
  (`Joseph.Schedules.subscribe/0`), and the next-schedule button passes
  on each change to a firing (`:schedule_runs_changed`, as `refresh`).
  Either reads the list again.

  `on_mount/4`, in the `:device` live_session, passes the device's time
  zone, and opens the overlay when the address has `schedules=1`, with
  `schedule=<id>` for that schedule's detail view. `/schedules`, the page
  this replaced, redirects there (`JosephWeb.RetiredPageController`), and
  `assets/js/schedule_link.js` turns the old page's `#schedule-<id>`
  links into `schedule=<id>` before the page connects.
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 3, say: 3]

  alias Joseph.Schedules
  alias Joseph.Schedules.{Schedule, Scheduler, Zone}
  alias JosephWeb.{NextScheduleComponent, OverlayFeed, ScheduleWords}

  @id "schedules-menu"
  @back "Back to the list"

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
        open: params["schedules"] in ["1", "open", "true"],
        shown: params["schedule"]
      )
    end

    {:cont,
     OverlayFeed.attach(socket, :schedules_overlay,
       topic: "schedules",
       component: __MODULE__,
       id: @id,
       match: fn
         {:schedules_changed, _changes} -> {:ok, :schedules}
         _other -> :skip
       end
     )}
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       zone: nil,
       entries: [],
       problems: [],
       shown: nil,
       status: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :shown, :refresh, :changed]))

    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open -> open(socket, assigns[:shown])
        (assigns[:refresh] || assigns[:changed]) && socket.assigns.open -> load(socket)
        true -> socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket, nil)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event(_event, _params, %{assigns: %{open: false}} = socket),
    do: {:noreply, socket}

  def handle_event("show", %{"id" => id}, socket),
    do: {:noreply, socket |> assign(shown: shown(id), status: nil) |> load()}

  # A back sent from a step the overlay has already left is a second
  # press of the same Back (root_attrs/3), and goes no further.
  def handle_event("back", params, socket) do
    if Map.get(params, "from", back_label(socket.assigns.shown)) ==
         back_label(socket.assigns.shown),
       do: {:noreply, socket |> assign(shown: nil, status: nil) |> load()},
       else: {:noreply, socket}
  end

  def handle_event("pause", %{"id" => id, "paused" => paused}, socket) do
    paused = paused == "true"

    socket =
      case Schedules.set(id, "paused", paused) do
        {:ok, _schedule} ->
          Scheduler.plan()
          say(socket, :info, if(paused, do: "#{id} is paused.", else: "#{id} runs again."))

        {:error, :not_found} ->
          say(socket, :error, "#{id} is no longer there.")

        {:error, _reason} ->
          say(socket, :error, "#{id} could not be changed: its file could not be written.")
      end

    {:noreply, load(socket)}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    socket =
      case Schedules.delete(id) do
        :ok ->
          Scheduler.plan()
          socket |> assign(:shown, nil) |> say(:info, "Deleted #{id}.")

        {:error, :not_found} ->
          socket |> assign(:shown, nil) |> say(:error, "#{id} is no longer there.")

        {:error, _reason} ->
          say(socket, :error, "#{id} was not deleted: its file could not be removed.")
      end

    {:noreply, load(socket)}
  end

  defp open(socket, id) do
    tell_button(socket, true)
    socket |> assign(open: true, shown: shown(id), status: nil) |> load()
  end

  defp close(socket) do
    if socket.assigns.open, do: tell_button(socket, false)
    assign(socket, open: false, entries: [], problems: [], shown: nil, status: nil)
  end

  defp shown(id), do: if(Schedule.valid_id?(id), do: id)

  # The header's button, drawn by another component, says whether the
  # overlay is open.
  defp tell_button(socket, open) do
    if connected?(socket),
      do: send_update(NextScheduleComponent, id: NextScheduleComponent.id(), overlay_open: open)
  end

  defp load(socket) do
    entries =
      for entry <- Schedules.overview() do
        entry |> Map.put(:zone, Schedules.zone(entry.schedule)) |> Map.merge(repo(entry.schedule))
      end

    assign(socket, entries: entries, problems: Enum.sort(Schedules.problems()))
  end

  # The repository a schedule's tasks work in, with its git mode and the
  # lane the schedule names.
  defp repo(%Schedule{workspace: %{type: "repo", repo: repo} = spec}) do
    mode = Joseph.Workspaces.repo_path(repo) && Joseph.Workspaces.repo_mode(repo)
    %{repo: repo, mode: mode, lane: spec[:lane]}
  end

  defp repo(%Schedule{}), do: %{repo: nil, mode: nil, lane: nil}

  @doc "An instant as the clock shows it in a schedule's own zone: \"Mon 14 Dec 07:30 GMT there\"."
  def there(at, zone) do
    Calendar.strftime(Zone.local(at, zone), "%a %-d %b %H:%M %Z") <> " there"
  end

  defp back_label(nil), do: nil
  defp back_label(_shown), do: @back

  @impl true
  def render(assigns) do
    entry = assigns.shown && Enum.find(assigns.entries, &(&1.schedule.id == assigns.shown))
    assigns = assign(assigns, :entry, entry)

    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself, back_label(@shown))}>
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
        back={back_label(@shown)}
        back_focus={@shown && "schedules-item-#{@shown}-open"}
        status={@status}
      >
        <:summary>
          <%= if @shown do %>
            {@shown}
          <% else %>
            {count_label(@entries)}<span :if={@zone}>, times in {@zone}</span>
          <% end %>
        </:summary>

        <%= cond do %>
          <% @entry -> %>
            <.detail entry={@entry} zone={@zone} target={@myself} />
          <% @shown -> %>
            <p id="schedules-missing" class="overlay-row glass-solid text-sm text-ink-muted">
              There is no schedule called {@shown}.
            </p>
          <% true -> %>
            <.schedule_list
              entries={@entries}
              problems={@problems}
              zone={@zone}
              target={@myself}
            />
        <% end %>
      </.overlay>
    </div>
    """
  end

  attr :entries, :list, required: true
  attr :problems, :list, required: true
  attr :zone, :string, default: nil
  attr :target, :any, required: true

  defp schedule_list(assigns) do
    ~H"""
    <div id="schedules-list-view" class="space-y-2">
      <p
        :if={@entries == []}
        id="schedules-none"
        class="overlay-row glass-solid text-sm text-ink-muted"
      >
        There are no schedules. Ask Joseph for one, such as "check the build every weekday at 07:30".
      </p>

      <ul :if={@entries != []} id="schedules-list" class="space-y-2">
        <.row :for={entry <- @entries} entry={entry} zone={@zone} target={@target} />
      </ul>

      <section
        :if={@problems != []}
        id="schedules-problems"
        aria-labelledby="schedules-problems-title"
        class="overlay-row glass-solid text-sm"
      >
        <h3 id="schedules-problems-title" class="font-semibold text-error">
          {files_label(length(@problems))} in the schedules folder cannot be used
        </h3>
        <ul class="mt-1.5 space-y-1.5">
          <li :for={{file, reasons} <- @problems} id={"schedules-problem-#{dom_id(file)}"}>
            <code class="rounded-md bg-well px-1.5 py-0.5 text-xs text-ink">{file}</code>
            <span class="text-ink">{Enum.join(reasons, "; ")}</span>
          </li>
        </ul>
      </section>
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
        <button
          type="button"
          id={"#{@id}-open"}
          phx-click={JS.push("show", value: %{id: @entry.schedule.id}, target: @target)}
          class="group min-w-0 flex-1 text-left"
        >
          <span class="flex flex-wrap items-center gap-2 text-sm font-semibold">
            <span
              id={"#{@id}-name"}
              class="min-w-0 text-ink [overflow-wrap:anywhere] group-hover:underline"
            >
              {@entry.schedule.id}
            </span>
            <.chips id={@id} entry={@entry} />
          </span>
          <span class="mt-0.5 block text-xs text-ink-muted">
            <.when_words id={@id} schedule={@entry.schedule} />
            <.zone_label id={@id} entry={@entry} zone={@zone} />
          </span>
        </button>
        <.pause_button id={@id} schedule={@entry.schedule} target={@target} />
      </div>

      <dl class="mt-2 grid grid-cols-[auto_1fr] gap-x-3 gap-y-0.5 text-xs">
        <.runs id={@id} entry={@entry} zone={@zone} />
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

  attr :entry, :map, required: true
  attr :zone, :string, default: nil
  attr :target, :any, required: true

  defp detail(assigns) do
    assigns = assign(assigns, id: "schedules-detail", schedule: assigns.entry.schedule)

    ~H"""
    <section id="schedules-detail" aria-labelledby="schedules-detail-name" class="space-y-3">
      <div class="flex flex-wrap items-center gap-2 px-1">
        <h3
          id="schedules-detail-name"
          class="flex min-w-0 flex-1 flex-wrap items-center gap-2 text-sm font-semibold"
        >
          <span class="[overflow-wrap:anywhere]">{@schedule.id}</span>
          <.chips id={@id} entry={@entry} />
        </h3>
        <.pause_button id={@id} schedule={@schedule} target={@target} />
        <.action
          id="schedules-detail-delete"
          variant="danger"
          class="min-h-9 gap-1.5 text-xs"
          phx-click={JS.push("delete", value: %{id: @schedule.id}, target: @target)}
          data-confirm={"Delete the schedule #{@schedule.id}? It will not run again."}
          data-confirm-action="Delete"
          data-confirm-tone="danger"
        >
          <.icon name="hero-trash-mini" class="size-4" /> Delete
        </.action>
      </div>

      <div class="overlay-row glass-solid">
        <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs">
          <dt class="text-ink-muted">When</dt>
          <dd>
            <.when_words id={@id} schedule={@schedule} />
            <.zone_label id={@id} entry={@entry} zone={@zone} />
          </dd>
          <dt :if={ScheduleWords.described?(@schedule)} class="text-ink-muted">Expression</dt>
          <dd
            :if={ScheduleWords.described?(@schedule)}
            id={"#{@id}-raw"}
            class="font-mono text-ink [overflow-wrap:anywhere]"
          >
            {ScheduleWords.raw(@schedule)}
          </dd>
          <.runs id={@id} entry={@entry} zone={@zone} />
          <%= if @schedule.action == "send-to-session" do %>
            <dt class="text-ink-muted">Sends to</dt>
            <dd id={"#{@id}-session"}>
              the session <span class="font-semibold text-ink">{@schedule.session}</span>
            </dd>
          <% else %>
            <dt class="text-ink-muted">Works in</dt>
            <dd id={"#{@id}-workspace"} class="text-ink">{workspace(@entry)}</dd>
            <dt class="text-ink-muted">Runs with</dt>
            <dd id={"#{@id}-settings"} class="text-ink">
              <span id={"#{@id}-harness"}>{harness(@schedule.harness)}</span>
              · <span id={"#{@id}-model"}>{setting("model", @schedule.model)}</span>
              · <span id={"#{@id}-effort"}>{setting("effort", @schedule.effort)}</span>
            </dd>
          <% end %>
          <dt class="text-ink-muted">Reports</dt>
          <dd id={"#{@id}-report"} class="text-ink">{report(@schedule.report)}</dd>
          <dt class="text-ink-muted">Overlap</dt>
          <dd id={"#{@id}-overlap"} class="text-ink">{overlap(@schedule.overlap)}</dd>
          <dt class="text-ink-muted">Missed</dt>
          <dd id={"#{@id}-missed"} class="text-ink">{missed(@schedule.missed)}</dd>
        </dl>
      </div>

      <p
        :if={@entry.problem}
        id={"#{@id}-problem"}
        class="rounded-lg bg-error/10 px-2.5 py-1.5 text-xs text-error ring-1 ring-error/25"
      >
        Each run will fail as things stand: {@entry.problem}.
      </p>

      <section aria-labelledby={"#{@id}-prompt-title"}>
        <h4
          id={"#{@id}-prompt-title"}
          class="px-1 pb-1.5 text-xs font-semibold uppercase tracking-wide text-ink-muted"
        >
          {if @schedule.action == "send-to-session", do: "Message", else: "Brief"}
        </h4>
        <pre
          id={"#{@id}-prompt"}
          class="overflow-x-auto whitespace-pre-wrap break-words rounded-xl bg-well p-3 font-sans text-sm text-ink"
        >{@schedule.prompt}</pre>
      </section>

      <p id="schedules-detail-ask" class="px-1 text-xs text-ink-muted">
        To change anything else, such as when it runs, its time zone or its lane, ask Joseph.
      </p>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :entry, :map, required: true

  defp chips(assigns) do
    ~H"""
    <span :if={@entry.schedule.paused} id={"#{@id}-paused"} data-tone="warning" class="glass-chip">
      paused
    </span>
    <span :if={@entry.problem} id={"#{@id}-invalid"} data-tone="danger" class="glass-chip">
      cannot run
    </span>
    """
  end

  attr :id, :string, required: true
  attr :schedule, :any, required: true

  defp when_words(assigns) do
    ~H"""
    <%= if ScheduleWords.described?(@schedule) do %>
      <span id={"#{@id}-when"} title={ScheduleWords.raw(@schedule)} class="text-ink">
        {ScheduleWords.describe(@schedule)}
      </span>
    <% else %>
      <code id={"#{@id}-when"} class="rounded-md bg-well px-1 py-0.5 text-ink">
        {ScheduleWords.raw(@schedule)}
      </code>
    <% end %>
    """
  end

  # A schedule's zone, read-only, and only when it is not the browser's.
  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :zone, :string, default: nil

  defp zone_label(assigns) do
    ~H"""
    <span :if={@entry.zone && @entry.zone != @zone} id={"#{@id}-zone"}>
      in <span class="font-semibold text-ink">{@entry.zone}</span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :schedule, :any, required: true
  attr :target, :any, required: true

  defp pause_button(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id}-pause"}
      phx-click={
        JS.push("pause",
          value: %{id: @schedule.id, paused: to_string(!@schedule.paused)},
          target: @target
        )
      }
      aria-label={"#{if @schedule.paused, do: "Resume", else: "Pause"} #{@schedule.id}"}
      class="glass-btn min-h-9 shrink-0 gap-1.5 text-xs"
    >
      <.icon
        name={if @schedule.paused, do: "hero-play-mini", else: "hero-pause-mini"}
        class="size-4"
      />
      {if @schedule.paused, do: "Resume", else: "Pause"}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :zone, :string, default: nil

  defp runs(assigns) do
    assigns = assign(assigns, :away, assigns.entry.zone && assigns.entry.zone != assigns.zone)

    ~H"""
    <dt class="text-ink-muted">Next</dt>
    <dd id={"#{@id}-next"}>
      <%= if @entry.next_run_at do %>
        <.clock id={"#{@id}-next-at"} at={@entry.next_run_at} class="text-ink" />
        <span :if={@away} id={"#{@id}-next-there"} class="text-ink-muted">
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
        <span :if={@away} class="text-ink-muted">· {there(@entry.last_run_at, @entry.zone)}</span>
        <span :if={@entry.last_outcome} class="text-ink-muted">· {@entry.last_outcome}</span>
      <% else %>
        <span class="text-ink-muted">not yet</span>
      <% end %>
    </dd>
    """
  end

  defp workspace(%{repo: nil, schedule: %Schedule{workspace: nil}}),
    do: "the workspace the delegation policy gives"

  defp workspace(%{repo: nil, schedule: %Schedule{workspace: %{type: "named"} = spec}}),
    do: "the named workspace #{spec[:name]}"

  defp workspace(%{repo: nil, schedule: %Schedule{workspace: %{type: "scratch"}}}),
    do: "a scratch folder"

  defp workspace(%{repo: nil, schedule: %Schedule{workspace: %{type: "none"}}}),
    do: "no workspace"

  defp workspace(%{repo: nil, schedule: %Schedule{workspace: %{type: type}}}), do: type

  defp workspace(%{repo: repo} = entry) do
    branch = entry.schedule.workspace[:branch]
    "#{repo}, #{lane(entry)}" <> if(branch, do: ", from #{branch}", else: "")
  end

  defp lane(%{lane: lane}) when lane != nil, do: "#{lane} lane"
  defp lane(%{mode: "direct"}), do: "direct lane, as the repository's mode has it"
  defp lane(%{mode: nil}), do: "a repository that is not listed"
  defp lane(%{mode: _branch_or_mixed}), do: "branch lane, as the repository's mode has it"

  defp harness(nil), do: "the policy's harness"
  defp harness(name), do: name

  # A schedule's model or effort as its tasks are started with it.
  defp setting(what, nil), do: "the configured #{what}"

  defp setting(what, value),
    do: if(value == "default", do: "the harness's #{what}", else: "#{what} #{value}")

  # The settings as the file has them, with what each does where that is
  # built: digests are not, so `report` is Joseph's to apply.
  defp report(value), do: value

  defp overlap("skip"), do: "skip: no run while the last run's task is still open"
  defp overlap(value), do: "#{value}: the delegation policy decides"

  defp missed("skip"), do: "skip: a run more than a minute late is dropped"
  defp missed("run-once"), do: "run-once: one run for however many were missed"
  defp missed("run-all"), do: "run-all: every missed run, one after another"
  defp missed(value), do: value

  defp dom_id(file), do: String.replace(file, ~r/[^A-Za-z0-9_-]/, "-")

  defp count_label([]), do: "No schedules"

  defp count_label(entries) do
    paused = Enum.count(entries, & &1.schedule.paused)
    total = if length(entries) == 1, do: "1 schedule", else: "#{length(entries)} schedules"
    if paused > 0, do: "#{total}, #{paused} paused", else: total
  end

  defp files_label(1), do: "1 file"
  defp files_label(n), do: "#{n} files"
end
