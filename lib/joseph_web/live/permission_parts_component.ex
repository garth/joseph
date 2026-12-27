defmodule JosephWeb.PermissionPartsComponent do
  @moduledoc """
  A permission request too long to draw at once, a part at a time
  (`JosephWeb.PermissionComponents.view/1` cuts it). The buttons above and
  below a part lead to every other one, and each row says which of its lines
  are shown.

  The request's card gives a `view` and starts at the first part. The task's
  log gives the `request` and its number of `lines`, and nothing is worked
  out or drawn until it is asked for.
  """
  use JosephWeb, :live_component

  alias JosephWeb.PermissionComponents

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    now = socket.assigns

    {:ok,
     socket
     |> assign(:log?, Map.has_key?(now, :request))
     |> assign_new(:view, fn -> nil end)
     |> assign(:part, now[:part] || 1)}
  end

  @impl true
  def handle_event("part", %{"part" => part}, socket) do
    view = socket.assigns.view || PermissionComponents.view(socket.assigns.request)

    part =
      case Integer.parse(to_string(part)) do
        {n, ""} -> n |> max(1) |> min(length(view.parts))
        _ -> socket.assigns.part
      end

    {:noreply, assign(socket, view: view, part: part)}
  end

  @impl true
  def render(%{view: nil} = assigns) do
    ~H"""
    <div id={"#{@dom_id}-input"}>
      <button
        type="button"
        id={"#{@dom_id}-show"}
        class="glass-btn"
        phx-click={turn(@dom_id, 1, @myself)}
      >
        Show the request ({PermissionComponents.number(@lines)} lines)
      </button>
    </div>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, :count, length(assigns.view.parts))

    ~H"""
    <div
      id={"#{@dom_id}-input"}
      data-permission-part={@part}
      data-permission-parts={@count}
      tabindex="-1"
      class="min-w-0 space-y-2 outline-none"
    >
      <PermissionComponents.notice :if={@log?} id={@dom_id} view={@view} />
      <.pager
        :if={@count > 1}
        id={"#{@dom_id}-pager-top"}
        name="Parts, above the request"
        dom_id={@dom_id}
        part={@part}
        count={@count}
        target={@myself}
      />
      <PermissionComponents.part id={@dom_id} part={Enum.at(@view.parts, @part - 1)} />
      <.pager
        :if={@count > 1}
        id={"#{@dom_id}-pager-end"}
        name="Parts, below the request"
        dom_id={@dom_id}
        part={@part}
        count={@count}
        target={@myself}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :dom_id, :string, required: true
  attr :part, :integer, required: true
  attr :count, :integer, required: true
  attr :target, :any, required: true

  defp pager(assigns) do
    ~H"""
    <nav id={@id} aria-label={@name} class="flex items-center gap-1 text-xs">
      <button
        :for={
          {to, name, icon, off?} <- [
            {1, "First part", "hero-chevron-double-left", @part == 1},
            {@part - 1, "Previous part", "hero-chevron-left", @part == 1}
          ]
        }
        type="button"
        aria-label={name}
        title={name}
        disabled={off?}
        class="glass-btn glass-btn-quiet glass-btn-icon"
        phx-click={turn(@dom_id, to, @target)}
      >
        <.icon name={icon} class="size-4" />
      </button>
      <span class="px-1 font-medium tabular-nums">Part {@part} of {@count}</span>
      <button
        :for={
          {to, name, icon, off?} <- [
            {@part + 1, "Next part", "hero-chevron-right", @part == @count},
            {@count, "Last part", "hero-chevron-double-right", @part == @count}
          ]
        }
        type="button"
        aria-label={name}
        title={name}
        disabled={off?}
        class="glass-btn glass-btn-quiet glass-btn-icon"
        phx-click={turn(@dom_id, to, @target)}
      >
        <.icon name={icon} class="size-4" />
      </button>
    </nav>
    """
  end

  # The pressed button may be off in the part it leads to, so the focus goes
  # to the request, whose start that brings into view.
  defp turn(dom_id, part, target) do
    JS.push("part", value: %{part: part}, target: target) |> JS.focus(to: "##{dom_id}-input")
  end
end
