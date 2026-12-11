defmodule JosephWeb.ServerStatusComponent do
  @moduledoc """
  The host's CPU and memory use in the header, as two small meters with
  their percentages, labelled "CPU" and "Mem". The pair is one link to
  the server status page (LiveDashboard at `/dashboard/live`). It shows
  at every width: on a phone it is one of the few things the header keeps.

  `JosephWeb.Layouts.app/1` renders it, so no page passes anything in.
  The figures come from `Joseph.ServerStatus`, which samples the host
  once for the whole server: the component reads the latest sample when
  it mounts, and `on_mount/4`, in the `:device` live_session, subscribes
  the page to each new one and hands it on with `send_update/2`.
  """

  use JosephWeb, :live_component

  alias Joseph.ServerStatus

  @id "server-status"

  # From these percentages the meter turns to the warning colour, then
  # to the danger colour.
  @high 80
  @full 95

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device: passes each sample to the component."
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) do
      ServerStatus.subscribe()
      {:cont, attach_hook(socket, :server_status, :handle_info, &sampled/2)}
    else
      {:cont, socket}
    end
  end

  defp sampled({:server_status, %ServerStatus{} = sample}, socket) do
    send_update(__MODULE__, id: @id, sample: sample)
    {:halt, socket}
  end

  defp sampled(_message, socket), do: {:cont, socket}

  @impl true
  def mount(socket), do: {:ok, assign(socket, :sample, ServerStatus.current())}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :label, labels(assigns.sample))

    ~H"""
    <div id={@id} class="contents">
      <.link
        href={~p"/dashboard/live/os_mon"}
        id="nav-server-status"
        title={@label.title}
        aria-label={@label.aria}
        class="glass-btn glass-btn-quiet server-status min-w-0 shrink flex-col items-stretch justify-center gap-1 px-2 min-[21rem]:px-3"
      >
        <.meter id="server-cpu" name="CPU" value={@sample.cpu} />
        <.meter id="server-mem" name="Mem" value={@sample.memory} />
      </.link>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true

  defp meter(assigns) do
    ~H"""
    <span id={@id} class="flex items-center gap-1.5 text-[0.625rem] leading-none" aria-hidden="true">
      <span class="w-6 font-semibold text-ink-muted max-[21rem]:hidden">{@name}</span>
      <span class="server-meter min-w-3 shrink" data-level={level(@value)}>
        <i style={"width: #{width(@value)}%"}></i>
      </span>
      <span id={"#{@id}-value"} class="w-7 text-right font-medium text-ink tabular-nums">
        {ServerStatus.label(@value)}
      </span>
    </span>
    """
  end

  defp width(nil), do: 0
  defp width(value), do: round(value)

  defp level(nil), do: "unknown"
  defp level(value) when value >= @full, do: "full"
  defp level(value) when value >= @high, do: "high"
  defp level(_value), do: "normal"

  @doc """
  The link's accessible name and tooltip for a sample. The name, such as
  "Server status: CPU 23%, Mem 61%", holds the words the link shows, in
  the same order, so that someone who speaks to their device can say
  what they see.
  """
  def labels(%ServerStatus{} = sample) do
    %{
      aria: "Server status: CPU #{spoken(sample.cpu)}, Mem #{spoken(sample.memory)}",
      title: "Server status\nCPU #{ServerStatus.label(sample.cpu)}\nMemory #{memory(sample)}"
    }
  end

  defp spoken(nil), do: "not known"
  defp spoken(value), do: ServerStatus.label(value)

  defp memory(%{memory: percent, memory_used: used, memory_total: total})
       when is_integer(used) and is_integer(total) do
    "#{ServerStatus.label(percent)} (#{ServerStatus.gigabytes(used)} of #{ServerStatus.gigabytes(total)})"
  end

  defp memory(%{memory: percent}), do: ServerStatus.label(percent)
end
