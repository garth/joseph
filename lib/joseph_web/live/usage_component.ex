defmodule JosephWeb.UsageComponent do
  @moduledoc """
  The usage button in the header and the panel it opens over the page: a
  section for each harness and a row for each window or model limit
  (`Joseph.Usage.current/1`), with a meter, the share used, when it
  resets and how old the figure is. A tick on the meter marks where an
  even pace through the window would be now. On a wide screen the panel
  hangs under the button; on a phone it is a sheet from the bottom.

  `JosephWeb.Layouts.app/1` renders it, so every page has it without
  passing anything in. The panel is a non-modal dialog, rendered through a
  portal at the end of `body` so that the header's glass neither clips nor
  positions it. The button, Esc, a click outside it and its close button
  open and close it, and the `UsagePanel` hook (`assets/js/usage_panel.js`)
  places it under the button, moves the focus into it when it opens and
  back to the button when it closes.

  `on_mount/4`, in the `:device` live_session, subscribes the page to
  `Joseph.Usage.subscribe/0` and hands `:usage_changed` on to the
  component, which reads the figures again only while the panel is open.
  It also opens the panel when the address has `usage=1`, which is where
  the old `/usage` address now leads. Opening the panel asks the
  collector for fresh figures (`Joseph.Usage.refresh/2`), which it reads
  only when the sources' floors allow. A figure that is not being read
  again because nothing has been active lately says "no recent activity"
  beside its age, and one whose source failed says "stale". While open, the panel is drawn
  again every half minute, so that the times stay true.
  """

  use JosephWeb, :live_component

  alias Joseph.Usage

  import JosephWeb.JosephComponents, only: [duration_label: 1]

  @id "usage-menu"
  @tick :timer.seconds(30)

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc """
  `on_mount` for the pages of a logged-in device: passes changes to the
  figures to the component, and opens the panel for `usage=1`.
  """
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      Usage.subscribe()
      if open_param?(params), do: send_update(__MODULE__, id: @id, open: true)
      {:cont, attach_hook(socket, :usage_panel, :handle_info, &changed/2)}
    else
      {:cont, socket}
    end
  end

  defp open_param?(%{"usage" => value}), do: value in ["1", "open", "true"]
  defp open_param?(_params), do: false

  defp changed(:usage_changed, socket) do
    send_update(__MODULE__, id: @id, refresh: true)
    {:halt, socket}
  end

  defp changed(_message, socket), do: {:cont, socket}

  @impl true
  def mount(socket) do
    {:ok, assign(socket, open: false, harnesses: [], now: DateTime.utc_now(), timer: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :refresh, :tick]))

    socket =
      cond do
        assigns[:open] == true -> open(socket)
        assigns[:tick] && socket.assigns.open -> socket |> load() |> schedule()
        assigns[:refresh] && socket.assigns.open -> load(socket)
        true -> socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  # Opening the panel asks the remote sources for fresh figures, which
  # the collector does only when their floors allow; new figures arrive
  # as `:usage_changed`.
  defp open(socket) do
    if connected?(socket), do: Usage.refresh()
    socket |> assign(:open, true) |> load() |> schedule()
  end

  defp close(socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
    assign(socket, open: false, harnesses: [], timer: nil)
  end

  defp load(socket) do
    now = DateTime.utc_now()
    assign(socket, now: now, harnesses: Usage.current(now))
  end

  defp schedule(socket) do
    if connected?(socket) do
      if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)

      assign(
        socket,
        :timer,
        send_update_after(self(), __MODULE__, %{id: @id, tick: true}, @tick)
      )
    else
      socket
    end
  end

  @impl true
  def render(assigns) do
    # A stateful component needs a tag of its own at its root; the button
    # sits in a box the header's layout ignores. Esc is a window key, so
    # it is bound here, outside the portal, where tests can reach it.
    ~H"""
    <div
      id={@id}
      class="contents"
      phx-window-keydown={@open && JS.push("close", target: @myself)}
      phx-key={@open && "Escape"}
    >
      <button
        type="button"
        id="nav-usage"
        title="Usage"
        aria-label="Usage"
        aria-haspopup="dialog"
        aria-expanded={to_string(@open)}
        aria-controls={@open && "usage-panel"}
        phx-click={JS.push(if(@open, do: "close", else: "open"), target: @myself)}
        class={["glass-btn glass-btn-quiet glass-btn-icon", @open && "usage-open"]}
      >
        <.icon name="hero-chart-bar" class="size-5" />
      </button>

      <.portal id="usage-portal" target="body">
        <div :if={@open} id="usage-layer">
          <%!-- On a phone a scrim blurs the page behind the sheet; a tap
          on it is a click outside the panel, which closes it. --%>
          <div id="usage-scrim" class="usage-scrim glass-scrim" aria-hidden="true"></div>
          <section
            id="usage-panel"
            role="dialog"
            aria-labelledby="usage-title"
            aria-describedby="usage-subtitle"
            phx-hook="UsagePanel"
            data-anchor="nav-usage"
            phx-click-away={JS.push("close", target: @myself)}
            class="usage-panel glass glass-sheet"
          >
            <div class="usage-grip" aria-hidden="true"></div>
            <div class="flex items-center gap-3">
              <span class="grid size-10 shrink-0 place-items-center rounded-xl bg-fill">
                <.icon name="hero-chart-bar" class="size-5" />
              </span>
              <div class="min-w-0 flex-1">
                <h2
                  id="usage-title"
                  tabindex="-1"
                  class="text-lg font-bold tracking-tight focus:outline-none"
                >
                  Usage
                </h2>
                <p
                  id="usage-subtitle"
                  class="text-xs font-medium uppercase tracking-[0.14em] text-ink-muted"
                >
                  Plan allowances
                </p>
              </div>
              <button
                type="button"
                id="usage-close"
                aria-label="Close usage"
                title="Close"
                phx-click={JS.push("close", target: @myself)}
                class="glass-btn glass-btn-quiet glass-btn-icon"
              >
                <.icon name="hero-x-mark" class="size-5" />
              </button>
            </div>

            <p
              :if={@harnesses == []}
              id="usage-empty"
              class="mt-4 border-t border-rim pt-4 text-sm text-ink-muted"
            >
              Nothing has been read yet. Figures are read while a task or Joseph is working, and
              when this panel opens. Claude Code's arrive once an agent has had a reply.
            </p>

            <section
              :for={h <- @harnesses}
              id={"usage-#{h.harness}"}
              aria-labelledby={"usage-#{h.harness}-name"}
              class="mt-4 border-t border-rim pt-4"
            >
              <div class="flex items-center gap-2.5">
                <.icon name={harness_icon(h.harness)} class="size-5 shrink-0 text-ink-muted" />
                <h3 id={"usage-#{h.harness}-name"} class="font-semibold">{h.name}</h3>
                <span
                  :if={h.plan}
                  id={"usage-#{h.harness}-plan"}
                  class="truncate text-sm text-ink-muted"
                >
                  · {h.plan}
                </span>
                <span
                  id={"usage-#{h.harness}-state"}
                  class="glass-chip ml-auto shrink-0 text-xs font-semibold uppercase tracking-wide"
                  data-tone={tone(state_word(h))}
                >
                  {state_word(h)}
                </span>
              </div>

              <ul :if={h.annotations != []} class="mt-2 space-y-1">
                <li
                  :for={a <- h.annotations}
                  data-kind={a.kind}
                  class={[
                    "flex items-start gap-1.5 text-xs",
                    if(a.kind in [:not_allowed, :signed_out],
                      do: "text-[var(--glass-danger)]",
                      else: "text-ink-muted"
                    )
                  ]}
                >
                  <.icon
                    name={
                      if(a.kind == :not_signed_in,
                        do: "hero-information-circle",
                        else: "hero-exclamation-triangle"
                      )
                    }
                    class="mt-px size-3.5 shrink-0"
                  />
                  {a.message}
                </li>
              </ul>

              <ul :if={h.windows != []} class="mt-3 space-y-4">
                <li :for={w <- h.windows}>
                  <.window_row window={w} id={"usage-#{h.harness}-#{dom_id(w.window)}"} now={@now} />
                </li>
              </ul>
            </section>
          </section>
        </div>
      </.portal>
    </div>
    """
  end

  attr :window, :map, required: true
  attr :id, :string, required: true
  attr :now, :any, required: true

  defp window_row(assigns) do
    assigns = assign(assigns, :pace, pace(assigns.window, assigns.now))

    ~H"""
    <div
      id={@id}
      class="grid grid-cols-[minmax(4.5rem,7rem)_1fr_3.25rem] items-center gap-x-3 gap-y-1"
    >
      <span id={"#{@id}-label"} class="truncate text-sm font-medium" title={@window.label}>
        {@window.label}
      </span>
      <div
        id={"#{@id}-meter"}
        class="relative h-2 rounded-full bg-fill"
        role={@window.percent && "meter"}
        aria-labelledby={@window.percent && "#{@id}-label"}
        aria-valuemin={@window.percent && 0}
        aria-valuemax={@window.percent && 100}
        aria-valuenow={@window.percent && clamp(@window.percent)}
        aria-valuetext={@window.percent && value_text(@window, @pace, @now)}
      >
        <div
          :if={@window.percent}
          class={["h-full rounded-full", fill(@window.percent)]}
          style={"width: #{clamp(@window.percent)}%"}
        />
        <div
          :if={@pace}
          aria-hidden="true"
          class="absolute -top-1 h-4 w-0.5 rounded-full bg-ink-muted"
          style={"left: calc(#{@pace}% - 1px)"}
          title="Where an even pace through the window would be now"
        />
      </div>
      <span id={"#{@id}-percent"} class="text-right font-mono text-sm font-semibold tabular-nums">
        {if @window.percent, do: percent(@window.percent), else: "–"}
      </span>
      <p class="col-start-2 col-end-4 text-xs text-ink-muted">
        <span id={"#{@id}-reset"} title={@window.resets_at && DateTime.to_iso8601(@window.resets_at)}>
          {resets(@window, @now)}
        </span>
        · <span id={"#{@id}-age"}>read {ago(@window.observed_at, @now)}{age_note(@window)}</span>
      </p>
    </div>
    """
  end

  @doc false
  # What a screen reader says for a meter: the share, the reset and, when
  # the tick shows, where an even pace would be.
  def value_text(window, pace, now) do
    pace_words = if pace, do: ", an even pace would be at #{round(pace)}%", else: ""
    "#{percent(window.percent)} used, #{resets(window, now)}#{pace_words}"
  end

  defp state_word(h) do
    kinds = Enum.map(h.annotations, & &1.kind)

    cond do
      :not_allowed in kinds -> "Not allowed"
      :signed_out in kinds -> "Sign-in expired"
      :paused in kinds -> "Paused"
      Enum.any?(h.windows, &(&1.percent && &1.percent >= 100)) -> "Used up"
      Enum.any?(kinds, &(&1 != :not_signed_in)) -> "Check"
      h.windows == [] -> "No figures"
      not Map.get(h, :active, true) -> "Idle"
      true -> "Active"
    end
  end

  defp tone("Active"), do: "success"
  defp tone(word) when word in ["Check", "Paused"], do: "warning"
  defp tone(word) when word in ["No figures", "Idle"], do: nil
  defp tone(_word), do: "danger"

  defp harness_icon("claude-code"), do: "hero-sparkles"
  defp harness_icon("codex"), do: "hero-command-line"
  defp harness_icon("copilot"), do: "hero-code-bracket"
  defp harness_icon(_harness), do: "hero-cpu-chip"

  defp fill(p) when p >= 90, do: "bg-[var(--glass-danger)]"
  defp fill(p) when p >= 75, do: "bg-[var(--glass-warning)]"
  defp fill(_p), do: "bg-ink"

  defp clamp(p), do: p |> round() |> max(0) |> min(100)

  defp percent(p), do: "#{round(p)}%"

  # How far through the window now is, when its length and reset are known.
  defp pace(%{minutes: minutes, resets_at: %DateTime{} = resets_at, state: :current}, now)
       when is_integer(minutes) and minutes > 0 do
    left = DateTime.diff(resets_at, now)
    if left in 0..(minutes * 60), do: Float.round(100 - left / (minutes * 60) * 100, 1)
  end

  defp pace(_window, _now), do: nil

  defp resets(%{state: :reset, resets_at: at}, now), do: "reset #{span(now, at)} ago"
  defp resets(%{resets_at: nil}, _now), do: "no reset time given"
  defp resets(%{resets_at: at}, now), do: "resets in #{span(at, now)}"

  # Why a figure may be old: its source failed since, or nothing of its
  # harness has been active lately, so it is not being read again.
  defp age_note(%{stale: true}), do: ", stale"
  defp age_note(%{idle: true}), do: ", no recent activity"
  defp age_note(_window), do: ""

  defp ago(at, now) do
    case DateTime.diff(now, at) do
      s when s < 60 -> "just now"
      s -> "#{duration_label(s)} ago"
    end
  end

  defp span(later, earlier), do: duration_label(max(DateTime.diff(later, earlier), 0))

  defp dom_id(window), do: String.replace(window, ~r/[^A-Za-z0-9_-]/, "-")
end
