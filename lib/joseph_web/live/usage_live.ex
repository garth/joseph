defmodule JosephWeb.UsageLive do
  @moduledoc """
  The Usage page: how much of each plan's allowance is used
  (`Joseph.Usage`). Each harness has a card with a meter for each window,
  when the window resets, how old the figure is and which source gave it,
  and the turns that failed on a limit in the last week.

  The page is drawn again when the figures change and every half minute,
  so that the ages and the times left stay right. Refresh reads every
  source again, in a process of its own because Codex's app server takes
  a few seconds to answer, and says which sources it could not read.
  """

  use JosephWeb, :live_view

  alias Joseph.Usage

  @tick :timer.seconds(30)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Usage.subscribe()
      Process.send_after(self(), :tick, @tick)
    end

    {:ok,
     socket
     |> assign(:page_title, "Usage")
     |> assign(:enabled, Usage.enabled?())
     |> assign(:refreshing, false)
     |> load()}
  end

  defp load(socket) do
    now = DateTime.utc_now()
    harnesses = Usage.snapshot(now)
    used = for harness <- harnesses, window <- harness.windows, uniq: true, do: window.source

    socket
    |> assign(:now, now)
    |> assign(:harnesses, harnesses)
    |> assign(:sources, Usage.sources() |> Map.take(used) |> Enum.sort())
  end

  @impl true
  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick)
    {:noreply, load(socket)}
  end

  def handle_info(:usage_changed, socket), do: {:noreply, load(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("refresh", _params, %{assigns: %{refreshing: true}} = socket),
    do: {:noreply, socket}

  def handle_event("refresh", _params, socket) do
    {:noreply,
     socket
     |> assign(:refreshing, true)
     |> start_async(:refresh, fn -> Usage.refresh() end)}
  end

  @impl true
  def handle_async(:refresh, {:ok, []}, socket) do
    {:noreply, socket |> assign(:refreshing, false) |> load()}
  end

  def handle_async(:refresh, {:ok, failed}, socket) do
    names = failed |> Enum.map(&source_name(&1.source)) |> Enum.uniq() |> Enum.join(", ")

    {:noreply,
     socket
     |> assign(:refreshing, false)
     |> put_flash(:error, "Could not read #{names}. The figures from before are shown.")
     |> load()}
  end

  def handle_async(:refresh, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:refreshing, false)
     |> put_flash(:error, "The sources could not be read just now. Try again in a moment.")
     |> load()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-2xl space-y-6">
        <div class="glass glass-card p-5">
          <div class="flex items-start gap-3">
            <h1 class="min-w-0 flex-1 text-lg font-bold tracking-tight">Usage</h1>
            <.action id="usage-refresh" phx-click="refresh" disabled={@refreshing || !@enabled}>
              <.icon
                name="hero-arrow-path"
                class={
                  if(@refreshing,
                    do: "size-4 animate-spin motion-reduce:animate-none",
                    else: "size-4"
                  )
                }
              />
              {if @refreshing, do: "Reading", else: "Refresh"}
            </.action>
          </div>
          <p class="mt-1 text-sm text-ink-muted">
            How much of each plan's allowance is used. The plans are shared with everything
            else you run on them, so the figures are for the whole account. Use only rises
            until a window resets, so a figure whose reset is known is the least that is
            used until then.
          </p>
          <p :if={!@enabled} id="usage-off" class="mt-3 text-sm text-warning">
            Usage tracking is off (JOSEPH_USAGE=0), so nothing new is read.
          </p>
        </div>

        <section
          :for={harness <- @harnesses}
          id={"usage-#{harness.harness}"}
          class="glass glass-card p-5"
        >
          <div class="flex flex-wrap items-baseline gap-x-2">
            <h2 class="font-semibold tracking-tight">{harness.name}</h2>
            <span
              :if={harness.plan}
              id={"usage-#{harness.harness}-plan"}
              class="text-sm text-ink-muted"
            >
              {plan_label(harness.plan)}
            </span>
            <span class="ml-auto font-mono text-xs text-ink-faint">{harness.harness}</span>
          </div>

          <p
            :if={harness.allowed == false}
            id={"usage-#{harness.harness}-not-allowed"}
            class="mt-3 text-sm font-medium text-error"
          >
            Codex says this account may not use its plan's allowance now, whatever the
            figures below show.
          </p>
          <p
            :if={harness.account_changed_at}
            id={"usage-#{harness.harness}-account-changed"}
            class="mt-3 text-sm text-warning"
          >
            The account changed
            <.clock
              id={"usage-#{harness.harness}-account-changed-at"}
              at={harness.account_changed_at}
            />.
            Figures from the other account are left out.
          </p>
          <p
            :for={error <- harness.errors}
            id={"usage-#{harness.harness}-error-#{error.source}"}
            class="mt-3 text-sm text-warning"
          >
            {heading(source_name(error.source))} could not be read ({error.error}) since
            <.clock id={"usage-#{harness.harness}-error-#{error.source}-since"} at={error.since} />,
            so its figures may be old.
          </p>

          <p
            :if={harness.windows == []}
            id={"usage-#{harness.harness}-empty"}
            class="mt-3 text-sm text-ink-muted"
          >
            {empty_text(harness.harness)}
          </p>

          <ul class="mt-4 space-y-5">
            <li
              :for={window <- harness.windows}
              id={window_id(harness, window)}
              data-state={window.state}
              data-level={level(window)}
            >
              <div class="flex items-baseline gap-2">
                <span class="min-w-0 flex-1 truncate text-sm font-medium">{window.label}</span>
                <span
                  :if={window.state != :reset}
                  class={["text-sm font-semibold tabular-nums", level_text(level(window))]}
                >
                  {percent(window.used_percent)} used
                </span>
                <span :if={window.state == :reset} class="text-sm text-ink-muted">Has reset</span>
              </div>
              <%!-- A meter needs a value, so a window with no figure has a
                   plain empty bar, and its words say it has reset. --%>
              <div
                id={window_id(harness, window) <> "-meter"}
                role={if(measured?(window), do: "meter")}
                aria-hidden={if(!measured?(window), do: "true")}
                aria-label={if(measured?(window), do: "#{harness.name}, #{window.label}")}
                aria-valuemin={if(measured?(window), do: "0")}
                aria-valuemax={if(measured?(window), do: "100")}
                aria-valuenow={if(measured?(window), do: round(window.used_percent))}
                aria-valuetext={if(measured?(window), do: meter_text(window))}
                class="mt-1.5 h-2.5 overflow-hidden rounded-full bg-well ring-1 ring-rim"
              >
                <div
                  :if={window.state != :reset}
                  class={[
                    "h-full rounded-full transition-[width] duration-500 motion-reduce:transition-none",
                    level_fill(level(window))
                  ]}
                  style={"width: #{width(window.used_percent)}%"}
                >
                </div>
              </div>
              <p class="mt-1.5 flex flex-wrap gap-x-1.5 text-xs text-ink-muted">
                <span :if={window.state == :current && window.resets_at}>
                  {left(window)} left. Resets
                  <.clock id={window_id(harness, window) <> "-resets"} at={window.resets_at} />
                  (in {duration_label(window.resets_in)}).
                </span>
                <span :if={window.state == :uncertain}>
                  No reset time is known, so the window may have reset since.
                  <span :if={window.resets_by}>
                    It resets by
                    <.clock id={window_id(harness, window) <> "-resets-by"} at={window.resets_by} />
                    at the latest.
                  </span>
                </span>
                <span :if={window.state == :reset && window.resets_at}>
                  Reset <.clock id={window_id(harness, window) <> "-resets"} at={window.resets_at} />,
                  after the last reading ({percent(window.last_used_percent)} used then). Nothing
                  is known about the new window yet.
                </span>
                <span :if={window.state == :reset && !window.resets_at}>
                  Has reset since the last reading ({percent(window.last_used_percent)} used
                  then). Nothing is known about the new window yet.
                </span>
                <span>
                  Seen {age(window.age)}, from {source_name(window.source)}.
                </span>
              </p>
            </li>
          </ul>

          <div :if={harness.hits != []} id={"usage-#{harness.harness}-hits"} class="mt-5">
            <h3 class="text-xs font-semibold uppercase tracking-wide text-ink-muted">
              Limits hit in the last week
            </h3>
            <ul class="mt-2 space-y-2">
              <li :for={hit <- harness.hits} id={"usage-hit-#{hit.id}"} class="text-sm">
                <div class="flex flex-wrap items-baseline gap-x-2">
                  <.clock id={"usage-hit-#{hit.id}-at"} at={hit.inserted_at} class="text-ink-muted" />
                  <.link
                    :if={hit.session_id}
                    navigate={~p"/sessions/#{hit.session_id}"}
                    class="min-w-0 truncate font-medium underline decoration-rim underline-offset-2"
                  >
                    {hit.session_name || "A task"}
                  </.link>
                  <span :if={hit.model} class="font-mono text-xs text-ink-muted">{hit.model}</span>
                </div>
                <p :if={hit.resets_at} id={"usage-hit-#{hit.id}-resets"} class="mt-0.5 text-xs">
                  {hit_limit(hit)}
                  {if DateTime.compare(hit.resets_at, @now) == :gt, do: "resets", else: "reset"}
                  <.clock id={"usage-hit-#{hit.id}-resets-at"} at={hit.resets_at} />.
                </p>
                <p
                  :if={hit.message not in [nil, ""]}
                  class="mt-0.5 break-words text-xs text-ink-muted"
                >
                  {hit.message}
                </p>
              </li>
            </ul>
          </div>
        </section>

        <section :if={@sources != []} id="usage-sources" class="glass glass-card p-5">
          <h2 class="font-semibold tracking-tight">Where the figures come from</h2>
          <dl class="mt-3 space-y-3 text-sm">
            <div :for={{key, source} <- @sources} id={"usage-source-#{key}"}>
              <dt class="font-medium">{heading(source.name)}</dt>
              <dd class="mt-0.5 text-ink-muted">{source.about}</dd>
            </div>
          </dl>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp window_id(harness, window),
    do: "usage-#{harness.harness}-#{String.replace(window.key, ~r/[^A-Za-z0-9_-]/, "-")}"

  # The levels Claude's own meter uses: a warning from 75 per cent and
  # critical from 90.
  defp level(%{state: :reset}), do: "unknown"
  defp level(%{used_percent: used}) when is_number(used) and used >= 90, do: "critical"
  defp level(%{used_percent: used}) when is_number(used) and used >= 75, do: "warning"
  defp level(_window), do: "normal"

  defp level_fill("critical"), do: "bg-error"
  defp level_fill("warning"), do: "bg-warning"
  defp level_fill(_level), do: "glass-accent-fill"

  defp level_text("critical"), do: "text-error"
  defp level_text("warning"), do: "text-warning"
  defp level_text(_level), do: "text-ink"

  defp percent(nil), do: "An unknown share"
  defp percent(value), do: "#{value |> round() |> max(0) |> min(100)}%"

  # A sliver stays visible for anything used at all.
  defp width(nil), do: 0
  defp width(used) when used <= 0, do: 0
  defp width(used), do: (used / 1) |> max(2.0) |> min(100.0) |> Float.round(1)

  defp measured?(window), do: window.state != :reset and is_number(window.used_percent)

  defp meter_text(%{state: :uncertain} = window),
    do: "#{percent(window.used_percent)} used when last seen, and it may have reset since"

  defp meter_text(window), do: "#{percent(window.used_percent)} used"

  defp age(seconds) when seconds < 60, do: "just now"
  defp age(seconds), do: duration_label(seconds) <> " ago"

  # What is left is shown from the rounded figure used, so that the two
  # add up to 100.
  defp left(%{used_percent: used}) when is_number(used),
    do: percent(100 - (used |> round() |> max(0) |> min(100)))

  defp left(_window), do: percent(nil)

  defp heading(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp heading(name), do: name

  defp source_name(source) do
    case Usage.sources()[source] do
      %{name: name} -> name
      _ -> source
    end
  end

  defp hit_limit(%{limit: limit}) when is_binary(limit) and limit != "",
    do: "The #{limit} limit"

  defp hit_limit(_hit), do: "The limit"

  defp plan_label(plan), do: String.capitalize(plan) <> " plan"

  defp empty_text("claude-code"),
    do: "No figures yet. Claude Code gives them once one of the server's agents has had a reply."

  defp empty_text("codex"),
    do: "No figures yet. Codex is asked for them every few minutes."

  defp empty_text(_harness), do: "No figures yet."
end
