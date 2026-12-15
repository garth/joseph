defmodule JosephWeb.MemoryComponent do
  @moduledoc """
  The memory button in the header and the overlay it opens: what Joseph
  remembers (`Joseph.Memory`), for itself or for one repository, by type,
  each memory with its name, description, source and any problem, and the
  index's length.

  The button and the overlay are `JosephWeb.OverlayComponents.overlay/1`,
  the same as the workspaces and history overlays'. Below the `sm` width
  the phone's menu has a Memory item that opens it. Its DOM ids begin with
  `memories-`, because the Memory page's own begin with `memory-` and the
  overlay can open over that page.

  Choosing a memory goes to the Memory page (`JosephWeb.MemoryLive`,
  `/memory?scope=...&file=...`), which shows it and edits it as a whole
  file, deletes it and imports Claude Code memory folders. The overlay
  reads the list when it opens and when the scope changes; it does not
  follow changes made while it is open.

  `on_mount/4`, in the `:device` live_session, opens it when the address
  has `memory=1`, with `memory_scope` for a scope (`repo:<name>`).
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 2]

  alias Joseph.Memory

  @id "memories-menu"

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) and params["memory"] in ["1", "open", "true"] do
      send_update(__MODULE__, id: @id, open: true, scope: params["memory_scope"])
    end

    {:cont, socket}
  end

  @impl true
  def mount(socket) do
    {:ok, assign(socket, open: false, scope: :joseph, scopes: [], groups: [], index: "")}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :scope]))

    socket =
      if assigns[:open] == true and not socket.assigns.open,
        do: open(socket, assigns[:scope]),
        else: socket

    {:ok, socket}
  end

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket, nil)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("scope", %{"scope" => key}, socket) do
    if socket.assigns.open,
      do: {:noreply, socket |> assign(:scope, scope(key)) |> load()},
      else: {:noreply, socket}
  end

  defp open(socket, key), do: socket |> assign(open: true, scope: scope(key)) |> load()

  defp close(socket), do: assign(socket, open: false, groups: [], index: "", scope: :joseph)

  # A scope the server knows, or Joseph's own.
  defp scope(key) do
    scope = Memory.from_key(to_string(key))
    if scope in Memory.scopes(), do: scope, else: :joseph
  end

  defp load(socket) do
    scope = socket.assigns.scope

    assign(socket,
      enabled: Memory.enabled?(),
      scopes: Memory.scopes(),
      groups: scope |> Memory.list() |> groups(),
      index: Memory.index(scope)
    )
  end

  @doc """
  The memories of a scope in groups by type, in the order the Memory page
  and the overlay show them: `{type, title, entries}`, empty groups left
  out, and those with no known type last.
  """
  def groups(memories) do
    groups =
      for {type, title} <- [
            {"user", "About you"},
            {"feedback", "How you want things done"},
            {"project", "Projects"},
            {"reference", "Where things are"}
          ],
          entries = Enum.filter(memories, &(&1.type == type)),
          entries != [],
          do: {type, title, entries}

    others = Enum.reject(memories, &(&1.type in Memory.types()))
    if others == [], do: groups, else: groups ++ [{"other", "Without a type", others}]
  end

  @doc "The Memory page's address for a scope and, if given, one of its files."
  def memory_path(:joseph, nil), do: ~p"/memory"
  def memory_path(scope, nil), do: ~p"/memory?#{[scope: Memory.key(scope)]}"
  def memory_path(scope, file), do: ~p"/memory?#{[scope: Memory.key(scope), file: file]}"

  @doc false
  def dom_id(file), do: String.replace(file, ~r/[^A-Za-z0-9_-]/, "-")

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :count, Enum.sum(for {_, _, e} <- assigns.groups, do: length(e)))

    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself)}>
      <.overlay
        name="memories"
        open={@open}
        target={@myself}
        title="Memory"
        icon="hero-light-bulb"
        close_label="Close memory"
        panel_class="memories-panel"
      >
        <:summary>
          {count_label(@count)} {if @scope == :joseph,
            do: "of Joseph's own",
            else: "about #{Memory.label(@scope)}"}
        </:summary>
        <:head>
          <nav
            :if={length(@scopes) > 1}
            id="memories-scopes"
            aria-label="Whose memory"
            class="mt-3 flex flex-wrap items-center gap-1.5 text-xs"
          >
            <button
              :for={scope <- @scopes}
              type="button"
              id={"memories-scope-#{Memory.key(scope) |> String.replace(":", "-")}"}
              aria-pressed={to_string(scope == @scope)}
              phx-click={JS.push("scope", value: %{scope: Memory.key(scope)}, target: @myself)}
              class={["glass-btn overlay-chip", scope == @scope && "glass-btn-primary"]}
            >
              {Memory.label(scope)}
            </button>
          </nav>
        </:head>

        <div class="space-y-4">
          <p :if={!@enabled} id="memories-off" class="px-1 text-sm text-warning">
            Memory is off, so neither Joseph nor tasks see it. Turn it on in <.link
              navigate={~p"/settings"}
              class="underline"
            >Settings</.link>.
          </p>

          <section
            :for={{type, title, entries} <- @groups}
            id={"memories-type-#{type}"}
            aria-labelledby={"memories-type-#{type}-title"}
          >
            <h3
              id={"memories-type-#{type}-title"}
              class="px-1 pb-1.5 text-xs font-semibold uppercase tracking-wide text-ink-muted"
            >
              {title}
            </h3>
            <ul class="space-y-2">
              <li :for={m <- entries} id={"memories-entry-#{dom_id(m.file)}"}>
                <.link
                  navigate={memory_path(@scope, m.file)}
                  id={"memories-entry-#{dom_id(m.file)}-link"}
                  class="overlay-row glass-solid group"
                >
                  <p class="flex flex-wrap items-center gap-2 text-sm font-semibold">
                    <span class="min-w-0 [overflow-wrap:anywhere] group-hover:underline">
                      {m.name || m.file}
                    </span>
                    <span :if={m.source} class="glass-chip" data-tone="info">{m.source}</span>
                    <span :if={!m.indexed} class="glass-chip" data-tone="warning">
                      not in index
                    </span>
                    <span :if={m.problem} class="glass-chip" data-tone="danger">problem</span>
                  </p>
                  <p :if={m.description} class="mt-0.5 text-sm text-ink-muted">
                    {m.description}
                  </p>
                  <p :if={m.problem} class="mt-0.5 text-xs text-error">{m.problem}</p>
                  <p class="mt-0.5 truncate font-mono text-[0.6875rem] text-ink-faint">
                    {m.file}<span :if={m.modified}> · changed {m.modified}</span>
                  </p>
                </.link>
              </li>
            </ul>
          </section>

          <p
            :if={@groups == []}
            id="memories-empty"
            class="overlay-row glass-solid text-sm text-ink-muted"
          >
            {if @scope == :joseph,
              do: "Joseph remembers nothing yet.",
              else: "Joseph has kept nothing about #{Memory.label(@scope)} yet."}
          </p>

          <div
            id="memories-footer"
            class="flex flex-wrap items-center gap-x-3 gap-y-2 px-1 text-xs text-ink-muted"
          >
            <span id="memories-index" class="mr-auto">
              <%= if @index == "" do %>
                No index yet.
              <% else %>
                <.link
                  navigate={memory_path(@scope, Memory.index_name())}
                  id="memories-index-open"
                  class="text-primary underline-offset-2 hover:underline"
                >
                  MEMORY.md
                </.link>
                has {index_lines(@index)}.
              <% end %>
            </span>
            <.link
              navigate={memory_path(@scope, nil)}
              id="memories-page"
              class="glass-btn min-h-9 gap-1.5 text-xs"
            >
              <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" /> Open the Memory page
            </.link>
          </div>
        </div>
      </.overlay>
    </div>
    """
  end

  defp count_label(1), do: "1 memory"
  defp count_label(n), do: "#{n} memories"

  defp index_lines(index) do
    case index |> String.trim() |> String.split("\n") |> length() do
      1 -> "one line"
      n -> "#{n} lines"
    end
  end
end
