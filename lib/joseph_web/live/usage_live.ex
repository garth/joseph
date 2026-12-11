defmodule JosephWeb.UsageLive do
  @moduledoc """
  The Usage page: a panel with a section for each harness and a row for
  each window or model limit (`Joseph.Usage.current/1`), with a meter, the
  share used, when it resets and how old the figure is. A tick on the
  meter marks where an even pace through the window would be now.

  It is drawn again when a reading arrives and every half minute, so that
  the times stay true.
  """

  use JosephWeb, :live_view

  alias Joseph.Usage

  import JosephWeb.JosephComponents, only: [duration_label: 1]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Usage.subscribe()
      :timer.send_interval(:timer.seconds(30), :tick)
    end

    {:ok, socket |> assign(:page_title, "Usage") |> load()}
  end

  @impl true
  def handle_info(message, socket) when message in [:usage_changed, :tick],
    do: {:noreply, load(socket)}

  defp load(socket) do
    now = DateTime.utc_now()
    assign(socket, now: now, harnesses: Usage.current(now))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section
        id="usage"
        class="glass glass-card mx-auto max-w-xl p-5 sm:p-6"
        aria-labelledby="usage-title"
      >
        <div class="flex items-center gap-3">
          <span class="grid size-10 place-items-center rounded-xl bg-fill">
            <.icon name="hero-chart-bar" class="size-5" />
          </span>
          <div>
            <h1 id="usage-title" class="text-lg font-bold tracking-tight">Usage</h1>
            <p class="text-xs font-medium uppercase tracking-[0.14em] text-ink-muted">
              Plan allowances
            </p>
          </div>
        </div>

        <p
          :if={@harnesses == []}
          id="usage-empty"
          class="mt-5 border-t border-rim pt-5 text-sm text-ink-muted"
        >
          Nothing has been read yet. Claude Code's figures arrive once an agent has had a reply,
          and Codex's within a few minutes of the server starting.
        </p>

        <div :for={h <- @harnesses} id={"usage-#{h.harness}"} class="mt-5 border-t border-rim pt-5">
          <div class="flex items-center gap-2.5">
            <.icon name={harness_icon(h.harness)} class="size-5 shrink-0 text-ink-muted" />
            <h2 class="font-semibold">{h.name}</h2>
            <span :if={h.plan} class="truncate text-sm text-ink-muted">· {h.plan}</span>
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
                if(a.kind in [:error, :paused],
                  do: "text-ink-muted",
                  else: "text-[var(--glass-danger)]"
                )
              ]}
            >
              <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
              {a.message}
            </li>
          </ul>

          <ul class="mt-3 space-y-4">
            <li :for={w <- h.windows}>
              <.window_row window={w} id={"usage-#{h.harness}-#{dom_id(w.window)}"} now={@now} />
            </li>
          </ul>
        </div>
      </section>
    </Layouts.app>
    """
  end

  attr :window, :map, required: true
  attr :id, :string, required: true
  attr :now, :any, required: true

  defp window_row(assigns) do
    ~H"""
    <div
      id={@id}
      class="grid grid-cols-[minmax(4.5rem,7rem)_1fr_3.25rem] items-center gap-x-3 gap-y-1"
    >
      <span id={"#{@id}-label"} class="truncate text-sm font-medium">{@window.label}</span>
      <div
        id={"#{@id}-meter"}
        class="relative h-2 rounded-full bg-fill"
        role={@window.percent && "meter"}
        aria-labelledby={"#{@id}-label"}
        aria-valuemin={@window.percent && 0}
        aria-valuemax={@window.percent && 100}
        aria-valuenow={@window.percent && round(@window.percent)}
        aria-valuetext={
          @window.percent && "#{percent(@window.percent)} used, #{resets(@window, @now)}"
        }
      >
        <div
          :if={@window.percent}
          class={["h-full rounded-full", fill(@window.percent)]}
          style={"width: #{min(@window.percent, 100)}%"}
        />
        <div
          :if={pace(@window, @now)}
          class="absolute -top-1 h-4 w-0.5 rounded-full bg-ink-muted"
          style={"left: calc(#{pace(@window, @now)}% - 1px)"}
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
        ·
        <span id={"#{@id}-age"}>read {ago(@window.observed_at, @now)}{if @window.stale,
          do: ", stale"}</span>
      </p>
    </div>
    """
  end

  defp state_word(h) do
    cond do
      Enum.any?(h.annotations, &(&1.kind == :not_allowed)) -> "Not allowed"
      Enum.any?(h.annotations, &(&1.kind == :signed_out)) -> "Sign-in expired"
      Enum.any?(h.annotations, &(&1.kind == :paused)) -> "Paused"
      Enum.any?(h.windows, &(&1.percent && &1.percent >= 100)) -> "Used up"
      h.annotations != [] -> "Check"
      true -> "Active"
    end
  end

  defp tone("Active"), do: "success"
  defp tone(word) when word in ["Check", "Paused"], do: "warning"
  defp tone(_word), do: "danger"

  defp harness_icon("claude-code"), do: "hero-sparkles"
  defp harness_icon("codex"), do: "hero-command-line"
  defp harness_icon(_harness), do: "hero-cpu-chip"

  defp fill(p) when p >= 90, do: "bg-[var(--glass-danger)]"
  defp fill(p) when p >= 75, do: "bg-[var(--glass-warning)]"
  defp fill(_p), do: "bg-ink"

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

  defp ago(at, now) do
    case DateTime.diff(now, at) do
      s when s < 60 -> "just now"
      s -> "#{duration_label(s)} ago"
    end
  end

  defp span(later, earlier), do: duration_label(max(DateTime.diff(later, earlier), 0))

  defp dom_id(window), do: String.replace(window, ~r/[^A-Za-z0-9_-]/, "-")
end
