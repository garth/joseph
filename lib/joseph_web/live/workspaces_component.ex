defmodule JosephWeb.WorkspacesComponent do
  @moduledoc """
  The workspaces button in the header and the overlay it opens: a
  read-only list of every workspace the server knows about
  (`Joseph.Workspaces.Overview`), each with its type, its size on disk,
  and for a git workspace the repository's git mode, its lane and its
  branch, with a link to the task that used it last.

  It opens and closes as the widgets overlay does
  (`JosephWeb.WidgetsComponent`): a non-modal dialog in a portal at the
  end of `body`, under the header on a wide screen and a sheet from the
  bottom on a phone, closed by the button, Esc, a click outside it or its
  close button. The `WorkspacesPanel` hook (`assets/js/workspaces.js`)
  moves the focus into it and back. Below the `sm` width the header has no
  room for the button, so the phone's menu has a Workspaces item that
  opens the same overlay.

  The list is read when the overlay opens. Sizes come from
  `Joseph.Workspaces.Sizes`, which measures away from the page: the
  overlay shows the figures it has at once, asks for the stale ones to be
  measured again, and draws each new figure as it arrives (the page is
  subscribed only while the overlay is open). A row whose figure is on its
  way says so.

  `on_mount/4`, in the `:device` live_session, passes the figures on to
  the component and opens the overlay when the address has
  `workspaces=1`.
  """

  use JosephWeb, :live_component

  alias Joseph.Workspaces.{Overview, Sizes}

  import JosephWeb.JosephComponents, only: [code_link: 1, status: 1]

  @id "workspaces-menu"

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      if open_param?(params), do: send_update(__MODULE__, id: @id, open: true)
      {:cont, attach_hook(socket, :workspaces_panel, :handle_info, &size/2)}
    else
      {:cont, socket}
    end
  end

  defp open_param?(%{"workspaces" => value}), do: value in ["1", "open", "true"]
  defp open_param?(_params), do: false

  defp size({:workspace_size, path, size}, socket) do
    send_update(__MODULE__, id: @id, size: {path, size})
    {:halt, socket}
  end

  defp size(_message, socket), do: {:cont, socket}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       entries: [],
       editor: false,
       sizes: %{},
       measuring: MapSet.new(),
       sort: :type,
       subscribed: false
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :size]))

    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open -> open(socket)
        match?({_, _}, assigns[:size]) -> put_size(socket, assigns.size)
        true -> socket
      end

    {:ok, socket}
  end

  @impl true
  # As with the widgets button, the button sends "open" or "close" for
  # the state it was drawn in, never a toggle: a tap on it while the
  # overlay is open is also a click away, which sends "close" first.
  def handle_event("open", _params, socket), do: {:noreply, open(socket)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("sort", %{"by" => by}, socket) when by in ["type", "size"],
    do: {:noreply, assign(socket, :sort, String.to_existing_atom(by))}

  def handle_event("refresh", _params, socket) do
    if socket.assigns.open do
      {:noreply, socket |> assign(:entries, Overview.list()) |> measure(force: true)}
    else
      {:noreply, socket}
    end
  end

  defp open(socket) do
    socket = if connected?(socket), do: subscribe(socket), else: socket

    socket
    |> assign(open: true, entries: Overview.list(), editor: Joseph.Editor.enabled?())
    |> measure()
  end

  defp close(socket) do
    if socket.assigns.subscribed, do: Sizes.unsubscribe()

    assign(socket,
      open: false,
      entries: [],
      sizes: %{},
      measuring: MapSet.new(),
      subscribed: false
    )
  end

  defp subscribe(%{assigns: %{subscribed: true}} = socket), do: socket

  defp subscribe(socket) do
    Sizes.subscribe()
    assign(socket, :subscribed, true)
  end

  # Shows the figures there are and asks for the rest. The figures are
  # read after the request, so that one that came in between is not
  # missed.
  defp measure(socket, opts \\ []) do
    paths = socket.assigns.entries |> Enum.map(& &1.path) |> Enum.filter(&is_binary/1)

    measuring =
      if connected?(socket),
        do: Sizes.refresh(paths, Keyword.put(opts, :name, sizes_server())),
        else: MapSet.new()

    assign(socket, sizes: Sizes.lookup(paths, sizes_server()), measuring: measuring)
  end

  # The size server; tests name one of their own.
  defp sizes_server, do: Sizes.setting(:server) || Sizes

  defp put_size(socket, {path, size}) do
    if socket.assigns.open and Enum.any?(socket.assigns.entries, &(&1.path == path)) do
      assign(socket,
        sizes: Map.put(socket.assigns.sizes, path, size),
        measuring: MapSet.delete(socket.assigns.measuring, path)
      )
    else
      socket
    end
  end

  @doc """
  A size in bytes for a person: `512 B`, `3.4 KB`, `120 MB`, `1.2 GB`,
  counting in 1,024s.
  """
  def size_label(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  def size_label(bytes) when is_integer(bytes) do
    {value, unit} =
      Enum.reduce_while(~w(KB MB GB TB PB), bytes / 1, fn unit, value ->
        value = value / 1024
        if value < 1024 or unit == "PB", do: {:halt, {value, unit}}, else: {:cont, value}
      end)

    if value < 10,
      do: "#{:erlang.float_to_binary(value, decimals: 1)} #{unit}",
      else: "#{round(value)} #{unit}"
  end

  @impl true
  def render(assigns) do
    entries = Overview.sort(assigns.entries, assigns.sort, assigns.sizes)

    measured =
      for entry <- assigns.entries,
          %{bytes: bytes} when is_integer(bytes) <- [assigns.sizes[entry.path]],
          uniq: true,
          do: {entry.path, bytes}

    pending =
      Enum.count(assigns.entries, fn entry ->
        is_binary(entry.path) and MapSet.member?(assigns.measuring, entry.path) and
          not Map.has_key?(assigns.sizes, entry.path)
      end)

    assigns =
      assign(assigns,
        sorted: entries,
        total: measured |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
        any_measured: measured != [],
        pending: pending,
        partial: Enum.any?(assigns.sizes, fn {_path, size} -> size.partial end)
      )

    ~H"""
    <div
      id={@id}
      class="contents"
      phx-window-keydown={@open && JS.push("close", target: @myself)}
      phx-key={@open && "Escape"}
    >
      <button
        type="button"
        id="workspaces-toggle"
        title="Workspaces"
        aria-label="Workspaces"
        aria-haspopup="dialog"
        aria-expanded={to_string(@open)}
        aria-controls={@open && "workspaces-panel"}
        phx-click={JS.push(if(@open, do: "close", else: "open"), target: @myself)}
        class={[
          "glass-btn glass-btn-quiet glass-btn-icon hidden sm:inline-flex",
          @open && "widgets-open"
        ]}
      >
        <.icon name="hero-folder-open" class="size-5" />
      </button>

      <.portal id="workspaces-portal" target="body">
        <div :if={@open} id="workspaces-layer">
          <div id="workspaces-scrim" class="widgets-scrim glass-scrim" aria-hidden="true"></div>
          <section
            id="workspaces-panel"
            role="dialog"
            aria-labelledby="workspaces-title"
            aria-describedby="workspaces-summary"
            phx-hook="WorkspacesPanel"
            data-anchor="workspaces-toggle"
            data-fallback="nav-menu"
            phx-click-away={JS.push("close", target: @myself)}
            class="widgets-panel workspaces-panel glass glass-sheet"
          >
            <header id="workspaces-head" class="widgets-head">
              <div class="widgets-grip" aria-hidden="true"></div>
              <div class="flex items-center gap-3">
                <span class="grid size-10 shrink-0 place-items-center rounded-xl bg-fill">
                  <.icon name="hero-folder-open" class="size-5" />
                </span>
                <div class="min-w-0 flex-1">
                  <h2
                    id="workspaces-title"
                    tabindex="-1"
                    class="text-lg font-bold tracking-tight focus:outline-none"
                  >
                    Workspaces
                  </h2>
                  <p id="workspaces-summary" class="text-xs text-ink-muted">
                    {count_label(length(@entries))}<span :if={@any_measured} id="workspaces-total">, {if(
                      @partial,
                      do: "at least "
                    )}{size_label(@total)} in all</span><span
                      :if={@pending > 0}
                      id="workspaces-pending"
                    >, {@pending} still measuring</span>
                  </p>
                </div>
                <button
                  type="button"
                  id="workspaces-refresh"
                  title="Measure the sizes again"
                  aria-label="Measure the sizes again"
                  phx-click={JS.push("refresh", target: @myself)}
                  class="glass-btn glass-btn-quiet glass-btn-icon"
                >
                  <.icon
                    name="hero-arrow-path"
                    class={if(@pending > 0, do: "size-5 motion-safe:animate-spin", else: "size-5")}
                  />
                </button>
                <button
                  type="button"
                  id="workspaces-close"
                  aria-label="Close workspaces"
                  title="Close"
                  phx-click={JS.push("close", target: @myself)}
                  class="glass-btn glass-btn-quiet glass-btn-icon"
                >
                  <.icon name="hero-x-mark" class="size-5" />
                </button>
              </div>
              <div
                :if={@entries != []}
                id="workspaces-sort"
                role="group"
                aria-label="Sort workspaces"
                class="mt-3 flex items-center gap-1.5 text-xs"
              >
                <span class="mr-1 text-ink-muted">Sort</span>
                <button
                  :for={{by, label} <- [type: "By type", size: "By size"]}
                  type="button"
                  id={"workspaces-sort-#{by}"}
                  aria-pressed={to_string(@sort == by)}
                  phx-click={JS.push("sort", value: %{by: by}, target: @myself)}
                  class={["glass-btn workspaces-sort", @sort == by && "glass-btn-primary"]}
                >
                  {label}
                </button>
              </div>
            </header>

            <div id="workspaces-body" class="widgets-body">
              <p :if={@entries == []} id="workspaces-empty" class="text-sm text-ink-muted">
                No workspaces yet. They appear here once a repository is listed or a task has
                somewhere to work.
              </p>

              <ul :if={@entries != []} id="workspaces-list" class="space-y-2">
                <.row
                  :for={entry <- @sorted}
                  entry={entry}
                  code={@editor && Joseph.Editor.link_for(entry)}
                  size={@sizes[entry.path]}
                  measuring={is_binary(entry.path) and MapSet.member?(@measuring, entry.path)}
                />
              </ul>
            </div>
          </section>
        </div>
      </.portal>
    </div>
    """
  end

  defp count_label(1), do: "1 workspace"
  defp count_label(n), do: "#{n} workspaces"

  attr :entry, :map, required: true
  attr :code, :any, default: nil, doc: "the link that opens it in the editor, if there is one"
  attr :size, :map, default: nil
  attr :measuring, :boolean, required: true

  defp row(assigns) do
    ~H"""
    <li
      id={"workspace-#{@entry.id}"}
      data-kind={@entry.kind}
      class="workspaces-row glass-solid"
    >
      <span class="workspaces-icon" aria-hidden="true">
        <.icon name={kind_icon(@entry.kind)} class="size-4.5" />
      </span>
      <div class="min-w-0 flex-1">
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
          <span
            id={"workspace-#{@entry.id}-name"}
            class="min-w-0 font-semibold [overflow-wrap:anywhere]"
            title={@entry.path}
          >
            {@entry.name}
          </span>
          <span
            id={"workspace-#{@entry.id}-type"}
            class="glass-chip shrink-0"
            data-tone={kind_tone(@entry.kind)}
            title={kind_title(@entry.kind)}
          >
            {kind_label(@entry.kind)}
          </span>
        </div>
        <p
          :if={@entry.mode || @entry.branch}
          id={"workspace-#{@entry.id}-git"}
          class="mt-0.5 text-xs text-ink-muted"
        >
          {git_line(@entry)}
        </p>
        <p :if={@entry.path} class="mt-0.5 truncate font-mono text-[0.6875rem] text-ink-faint">
          {@entry.path}
        </p>
        <p
          :if={@entry.task}
          id={"workspace-#{@entry.id}-task"}
          class="workspaces-task mt-1.5 text-xs"
        >
          <span class="text-ink-muted">{task_word(@entry)}</span>
          <.link
            navigate={~p"/sessions/#{@entry.task.id}"}
            id={"workspace-#{@entry.id}-task-link"}
            class="font-medium text-primary underline-offset-2 [overflow-wrap:anywhere] hover:underline"
          >{@entry.task.name || "Untitled task"}</.link>
          <.status status={@entry.task.status} />
          <span :if={@entry.tasks > 1} class="text-ink-muted">
            and {@entry.tasks - 1} earlier
          </span>
        </p>
        <p :if={@code} class="mt-1.5 flex">
          <.code_link id={"workspace-#{@entry.id}-code"} href={@code} />
        </p>
      </div>
      <div id={"workspace-#{@entry.id}-size"} class="workspaces-size" aria-live="off">
        <.size_cell size={@size} measuring={@measuring} />
      </div>
    </li>
    """
  end

  attr :size, :map, default: nil
  attr :measuring, :boolean, required: true

  defp size_cell(%{size: %{bytes: bytes}} = assigns) when is_integer(bytes) do
    ~H"""
    <span class={["tabular-nums", @measuring && "opacity-60"]} title={size_title(@size)}>
      <span :if={@size.partial} class="text-ink-muted">at least </span>{size_label(@size.bytes)}
    </span>
    <span :if={@measuring} class="sr-only">, measuring again</span>
    """
  end

  defp size_cell(%{measuring: true} = assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1 text-ink-muted" data-loading>
      <.icon name="hero-arrow-path" class="size-3.5 motion-safe:animate-spin" />
      <span>Measuring</span>
    </span>
    """
  end

  defp size_cell(%{size: %{error: error}} = assigns) when error != nil do
    assigns = assign(assigns, :why, error_label(error))

    ~H"""
    <span class="text-ink-muted" title={@why}>
      <span aria-hidden="true">–</span><span class="sr-only">Size unknown: {@why}</span>
    </span>
    """
  end

  defp size_cell(assigns) do
    ~H"""
    <span class="text-ink-muted" title="Not measured">
      <span aria-hidden="true">–</span><span class="sr-only">Not measured</span>
    </span>
    """
  end

  defp size_title(%{partial: true}),
    do: "Some folders could not be read, so the size is at least this"

  defp size_title(_size), do: "Size on disk"

  defp error_label(:missing), do: "the folder is not there"
  defp error_label(:symlink), do: "the path is a link, which is not followed"
  defp error_label(:timeout), do: "measuring took too long"
  defp error_label(:no_du), do: "du is not installed"
  defp error_label(:not_a_directory), do: "the path is not a folder"
  defp error_label(:eacces), do: "the server may not read it"
  defp error_label(_error), do: "it could not be measured"

  defp kind_label(:repo), do: "repo"
  defp kind_label(:worktree), do: "worktree"
  defp kind_label(:clone), do: "old direct clone"
  defp kind_label(:named), do: "named"
  defp kind_label(:scratch), do: "scratch"
  defp kind_label(:none), do: "none"

  defp kind_title(:repo), do: "A repository listed in the server's configuration"
  defp kind_title(:worktree), do: "A git worktree on a task branch"

  defp kind_title(:clone),
    do:
      "The clone where tasks worked on the default branch before they worked in the " <>
        "listed checkout. The next task on the direct lane moves to the listed checkout, if " <>
        "nothing is left here that exists nowhere else"

  defp kind_title(:named), do: "A named workspace in the vault, kept from task to task"
  defp kind_title(:scratch), do: "A task's scratch area"
  defp kind_title(:none), do: "The private folder of a task with no workspace"

  defp kind_tone(:repo), do: "accent"
  defp kind_tone(kind) when kind in [:worktree, :clone], do: "info"
  defp kind_tone(:named), do: "success"
  defp kind_tone(_kind), do: nil

  defp kind_icon(:repo), do: "hero-archive-box"
  defp kind_icon(:worktree), do: "hero-code-bracket"
  defp kind_icon(:clone), do: "hero-code-bracket-square"
  defp kind_icon(:named), do: "hero-bookmark"
  defp kind_icon(:scratch), do: "hero-beaker"
  defp kind_icon(:none), do: "hero-folder"

  defp task_word(%{kind: kind}) when kind in [:repo, :named, :clone], do: "Last used by"
  defp task_word(_entry), do: "Task"

  @doc false
  # The git facts of an entry, in words: "git mode mixed (default lane
  # branch)" for a listed repository, with "direct lane on main" when
  # tasks have worked there on the direct lane, and the repository, lane,
  # branch and mode for a worktree or an old clone.
  def git_line(%{kind: :repo, lane: "direct", branch: branch} = entry) when is_binary(branch),
    do: mode_words(entry) <> " · direct lane on #{branch}"

  def git_line(%{kind: :repo} = entry), do: mode_words(entry)

  def git_line(entry) do
    [
      entry.repo,
      entry.lane && "#{entry.lane} lane",
      # A worktree is named after its branch already.
      entry.branch && entry.branch != entry.name && "on #{entry.branch}",
      entry.mode && mode_words(entry)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp mode_words(%{mode: "mixed", default_lane: lane}),
    do: "git mode mixed (default lane #{lane})"

  defp mode_words(%{mode: mode}), do: "git mode #{mode}"
end
