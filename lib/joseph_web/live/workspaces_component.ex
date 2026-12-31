defmodule JosephWeb.WorkspacesComponent do
  @moduledoc """
  The workspaces button in the header and the overlay it opens: a
  list of every workspace the server knows about
  (`Joseph.Workspaces.Overview`), each with its type, its size on disk,
  and for a git workspace the repository's git mode, its lane and its
  branch, with a link to the task that used it last.

  The list has one row for each repository, named workspace and the
  scratch group, by type and then by name (or by size). A repository's
  worktrees, and the scratch group's folders, are under a disclosure
  button (`#workspace-<id>-toggle`, with `aria-expanded`), closed when the
  overlay opens; the open ones are kept in `expanded` until it closes. A
  child is drawn only while its parent is open, newest first, and a child
  whose task is archived is dimmed. A group of more than ten shows ten at
  a time, with Previous and Next (`#workspace-<id>-pager`) and the range
  on show; the page of each group is kept in `pages`.

  Each row is two lines in a grid (`row/1`), with the VS Code and terminal
  buttons as icons on the right; `docs/architecture/workspaces.md`
  describes it.

  The button and the overlay are `JosephWeb.OverlayComponents.overlay/1`,
  shared with the history overlay, and open and close as the widgets
  overlay does (`JosephWeb.WidgetsComponent`): a non-modal dialog in a
  portal at the end of `body`, under the header on a wide screen and a
  sheet from the bottom on a phone, closed by the button, Esc, a click
  outside it or its close button. The `OverlayPanel` hook
  (`assets/js/overlay.js`) moves the focus into it and back. Below the
  `sm` width the header has no room for the button, so the phone's menu
  has a Workspaces item that opens the same overlay.

  The list is read when the overlay opens, in a task of its own
  (`start_async/3`), so the overlay opens at once with a loading line and
  closes at any time; a close gives the read up. Sizes come from
  `Joseph.Workspaces.Sizes`, which measures away from the page: the
  overlay shows every figure the cache has at once and asks for the stale
  ones of the folders on show to be measured again. The folders on show
  are the top-level rows' own and the page on show of each open group, so
  opening the overlay measures a few checkouts and a page of a group
  measures ten folders. New figures reach the component together, at most
  once in 250 milliseconds (`:flush` under `config :joseph,
  :workspace_sizes`), and only while the overlay is open: on a server with
  376 workspaces, drawing the whole list again for each figure held the
  page for over five seconds. A parent's size is its own folder's and its
  children's added up as far as they are measured (`Overview.total/2`),
  with "at least" until all are, and sorting by size uses it. A row whose
  figure is on its way says so.

  The list changes nothing, with one exception: a repository of a
  sandboxed task that the server kept after its task (`:kept`) has a
  Remove button (`#workspace-<id>-remove`). It opens a box under the row,
  `#workspace-<id>-removal`, that says what would be lost, which git is
  asked at that moment and away from the page, and the button in it
  deletes the folder. It deletes only what the box said: when that has
  changed meanwhile, the box says the new and asks again
  (`Joseph.Workspaces.discard/3`). What came of it is said in
  `#workspaces-status`.

  `on_mount/4`, in the `:device` live_session, passes the figures on to
  the component and opens the overlay when the address has
  `workspaces=1`.
  """

  use JosephWeb, :live_component

  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Overview, Sizes}

  import JosephWeb.JosephComponents,
    only: [code_link: 1, status: 1, terminal_button: 1, workspace_icon: 1]

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 2]

  @id "workspaces-menu"
  # Rows of a repository's worktrees, or of the scratch areas, on one page.
  @page_size 10
  # The size figures that arrive while the overlay is open are passed on
  # together, at most once in this many milliseconds.
  @flush_ms 250
  @pending {__MODULE__, :pending_sizes}

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "How many children a group shows on one page."
  def page_size, do: @page_size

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

  # Each figure is kept in the page's process and the lot is handed to
  # the component in one update a little later, so that a burst of
  # figures (dozens of small folders measured in a second) draws the list
  # once and not once for each.
  defp size({:workspace_size, path, size}, socket) do
    pending = Process.get(@pending, %{})
    if pending == %{}, do: Process.send_after(self(), {__MODULE__, :flush}, flush_ms())
    Process.put(@pending, Map.put(pending, path, size))
    {:halt, socket}
  end

  defp size({__MODULE__, :flush}, socket) do
    case Process.delete(@pending) do
      sizes when is_map(sizes) and sizes != %{} -> send_update(__MODULE__, id: @id, sizes: sizes)
      _ -> :ok
    end

    {:halt, socket}
  end

  defp size(_message, socket), do: {:cont, socket}

  defp flush_ms,
    do: :joseph |> Application.get_env(:workspace_sizes, []) |> Keyword.get(:flush, @flush_ms)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(closed_state())
     |> assign(editor: false, sort: :type, subscribed: false, failed: false)}
  end

  defp closed_state do
    [
      open: false,
      loading: false,
      force: false,
      entries: [],
      known: MapSet.new(),
      sizes: %{},
      measuring: MapSet.new(),
      expanded: MapSet.new(),
      pages: %{},
      removal: nil,
      said: nil
    ]
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :sizes, :icon_changed]))

    # A project's icon changed (the page says so): an open list is read
    # again, so that it shows the icon without being closed and opened.
    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open -> open(socket)
        is_map(assigns[:sizes]) -> put_sizes(socket, assigns.sizes)
        assigns[:icon_changed] == true and socket.assigns.open -> load(socket)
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

  # A repository or the scratch group shown or hidden. Its first page of
  # children is measured when it is shown.
  def handle_event("expand", %{"id" => id}, socket) when is_binary(id) do
    expanded = socket.assigns.expanded

    case group(socket, id) do
      nil ->
        {:noreply, socket}

      entry ->
        if MapSet.member?(expanded, id) do
          {:noreply, assign(socket, :expanded, MapSet.delete(expanded, id))}
        else
          socket = assign(socket, :expanded, MapSet.put(expanded, id))
          {:noreply, measure(socket, page_paths(entry, page(socket.assigns, id)))}
        end
    end
  end

  def handle_event("page", %{"id" => id, "to" => to}, socket) when to in ["previous", "next"] do
    with %{} = entry <- group(socket, id),
         true <- MapSet.member?(socket.assigns.expanded, id),
         current = page(socket.assigns, id),
         target = if(to == "next", do: current + 1, else: current - 1),
         true <- target >= 0 and target < pages(entry) do
      socket = assign(socket, :pages, Map.put(socket.assigns.pages, id, target))
      {:noreply, measure(socket, page_paths(entry, target))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("refresh", _params, socket) do
    if socket.assigns.open and not socket.assigns.loading,
      do: {:noreply, socket |> assign(force: true) |> load()},
      else: {:noreply, socket}
  end

  # What would be lost is looked up first, and shown, and only the button
  # beside it deletes.
  #
  # While a repository is being removed, neither another box nor `keep`
  # takes the place of its box, so what came of it is always said.
  def handle_event("removal", %{"id" => id}, socket) when is_binary(id) do
    case not removing?(socket.assigns.removal) && kept(socket, id) do
      false ->
        {:noreply, socket}

      nil ->
        {:noreply, socket}

      workspace ->
        {:noreply,
         socket
         |> assign(
           removal: %{id: id, loss: nil, changed: false, unknown: false, busy: true},
           said: nil
         )
         |> start_async(:removal, fn -> {id, Workspaces.would_lose(workspace)} end)}
    end
  end

  def handle_event("keep", _params, socket) do
    if removing?(socket.assigns.removal),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :removal, nil)}
  end

  # The step for a repository that the server could not read all of: the
  # user goes on although the list is not complete.
  def handle_event("unknown", %{"id" => id}, socket) do
    case socket.assigns.removal do
      %{id: ^id, loss: %{}, busy: false} = removal ->
        {:noreply, assign(socket, :removal, %{removal | unknown: true})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("remove", %{"id" => id}, socket) do
    with %{id: ^id, loss: %{} = loss, busy: false} = removal <- socket.assigns.removal,
         %{} = workspace <- kept(socket, id) do
      {:noreply,
       socket
       |> assign(removal: %{removal | busy: true}, said: nil)
       |> start_async(:removal, fn ->
         # In a process of its own, so that a page that goes, as when a
         # phone loses its connection, does not stop a deletion half way.
         deletion =
           Task.Supervisor.async_nolink(Joseph.Sessions.CleanupSupervisor, fn ->
             Workspaces.discard(workspace, loss, unknown: removal.unknown)
           end)

         {id, Task.await(deletion, :infinity)}
       end)}
    else
      _ -> {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:removal, {:ok, {id, answer}}, socket) do
    case {socket.assigns.removal, answer} do
      {_removal, {:removed, workspace}} ->
        {:noreply,
         socket
         |> assign(removal: nil, said: "The repository of #{workspace.branch} was removed.")
         |> reload()}

      {%{id: ^id} = removal, {:ok, loss}} ->
        {:noreply, assign(socket, :removal, %{removal | loss: loss, busy: false})}

      {%{id: ^id} = removal, {:changed, loss}} ->
        removal = %{removal | loss: loss, changed: true, unknown: false, busy: false}

        # Beside the box too, which is not on the page when the overlay was
        # closed meanwhile.
        said = "Nothing was removed: something in the repository has changed."
        {:noreply, assign(socket, removal: removal, said: said)}

      {%{id: ^id}, {:kept, reason}} ->
        {:noreply,
         socket
         |> assign(removal: nil, said: "#{outcome(reason)}: #{why(reason)}.")
         |> reload()}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_async(:removal, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket, removal: nil, said: "The server could not finish. Look at the list again.")}
  end

  def handle_async(:overview, {:ok, entries}, socket) do
    if socket.assigns.open do
      ids = MapSet.new(entries, & &1.id)
      by_id = Map.new(entries, &{&1.id, &1})

      pages =
        for {id, page} <- socket.assigns.pages,
            Map.has_key?(by_id, id),
            into: %{},
            do: {id, min(page, pages(by_id[id]) - 1)}

      socket =
        assign(socket,
          loading: false,
          entries: entries,
          known: entries |> Enum.flat_map(&Overview.paths/1) |> MapSet.new(),
          expanded: MapSet.intersection(socket.assigns.expanded, ids),
          pages: pages
        )

      opts = if socket.assigns.force, do: [force: true], else: []
      {:noreply, socket |> assign(:force, false) |> measure(shown_paths(socket.assigns), opts)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:overview, {:exit, reason}, socket) do
    if socket.assigns.open and reason != {:shutdown, :cancel} do
      {:noreply, assign(socket, loading: false, force: false, failed: true)}
    else
      {:noreply, socket}
    end
  end

  defp reload(socket), do: if(socket.assigns.open, do: load(socket), else: socket)

  defp kept(socket, "ws-" <> workspace_id = id) do
    entries = Enum.flat_map(socket.assigns.entries, &[&1 | &1.children])

    if Enum.any?(entries, &(&1.id == id and &1.kept)), do: Workspaces.get(workspace_id)
  end

  defp kept(_socket, _id), do: nil

  # The deletion is under way: the box has shown what goes, and waits.
  defp removing?(%{loss: %{}, busy: true}), do: true
  defp removing?(_removal), do: false

  defp outcome({:partly_removed, _reason}), do: "The removal was only partly done"
  defp outcome(_reason), do: "Nothing was removed"

  defp why({:git, output}), do: output
  defp why(reason), do: Workspaces.explain(reason) || "the server could not remove it"

  defp group(socket, id),
    do: Enum.find(socket.assigns.entries, &(&1.id == id and &1.children != []))

  defp open(socket) do
    socket = if connected?(socket), do: subscribe(socket), else: socket

    # A removal goes on while the overlay is closed, and its end is said
    # when it opens again.
    socket
    |> assign(Keyword.drop(closed_state(), [:removal, :said]))
    |> assign(open: true, editor: Joseph.Editor.enabled?())
    |> load()
  end

  # The list is read away from the page's process, so that the overlay
  # opens at once and Esc and the close button answer while it is read.
  defp load(socket) do
    socket = assign(socket, loading: true, failed: false)

    if connected?(socket),
      do: start_async(socket, :overview, list_fun()),
      else: socket
  end

  # Tests may name a function of their own under `config :joseph,
  # :workspace_sizes, list:`, to hold the list back.
  defp list_fun,
    do:
      :joseph
      |> Application.get_env(:workspace_sizes, [])
      |> Keyword.get(:list, &Overview.list/0)

  defp close(socket) do
    if socket.assigns.subscribed, do: Sizes.unsubscribe()
    socket = if socket.assigns.loading, do: cancel_async(socket, :overview), else: socket
    removal = if removing?(socket.assigns.removal), do: socket.assigns.removal

    socket
    |> assign(closed_state())
    |> assign(subscribed: false, removal: removal)
  end

  defp subscribe(%{assigns: %{subscribed: true}} = socket), do: socket

  defp subscribe(socket) do
    Sizes.subscribe()
    assign(socket, :subscribed, true)
  end

  @doc false
  # The page a group is on (from 0), and how many it has.
  def page(assigns, id), do: Map.get(assigns.pages, id, 0)

  defp pages(entry), do: max(div(length(entry.children) + @page_size - 1, @page_size), 1)

  defp page_children(entry, page), do: Enum.slice(entry.children, page * @page_size, @page_size)

  defp page_paths(entry, page),
    do: entry |> page_children(page) |> Enum.map(& &1.path) |> Enum.filter(&is_binary/1)

  # The folders on show: each top-level entry's own, and the page on show
  # of each expanded group. Only these are measured, so opening the
  # overlay on a server with a few hundred worktrees runs a handful of
  # `du`s.
  defp shown_paths(assigns) do
    Enum.flat_map(assigns.entries, fn entry ->
      own = List.wrap(entry.path)

      if MapSet.member?(assigns.expanded, entry.id),
        do: own ++ page_paths(entry, page(assigns, entry.id)),
        else: own
    end)
    |> Enum.filter(&is_binary/1)
  end

  # Asks for `paths` to be measured and shows every figure there is,
  # those of folders nobody asked to measure included: a figure in the
  # cache costs nothing. The figures are read after the request, so that
  # one that came in between is not missed.
  defp measure(socket, paths, opts \\ []) do
    measuring =
      if connected?(socket),
        do: Sizes.refresh(paths, Keyword.put(opts, :name, sizes_server())),
        else: MapSet.new()

    assign(socket,
      sizes: Sizes.lookup(MapSet.to_list(socket.assigns.known), sizes_server()),
      measuring: MapSet.union(socket.assigns.measuring, measuring)
    )
  end

  # The size server; tests name one of their own.
  defp sizes_server, do: Sizes.setting(:server) || Sizes

  defp put_sizes(socket, sizes) do
    sizes = Map.filter(sizes, fn {path, _size} -> MapSet.member?(socket.assigns.known, path) end)

    if socket.assigns.open and sizes != %{} do
      assign(socket,
        sizes: Map.merge(socket.assigns.sizes, sizes),
        measuring: MapSet.difference(socket.assigns.measuring, MapSet.new(Map.keys(sizes)))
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
    paths = MapSet.to_list(assigns.known)

    measured =
      for path <- paths,
          %{bytes: bytes} when is_integer(bytes) <- [assigns.sizes[path]],
          do: bytes

    pending =
      assigns
      |> shown_paths()
      |> Enum.uniq()
      |> Enum.count(
        &(MapSet.member?(assigns.measuring, &1) and not Map.has_key?(assigns.sizes, &1))
      )

    assigns =
      assign(assigns,
        sorted: entries,
        total: Enum.sum(measured),
        any_measured: measured != [],
        pending: pending,
        # "At least" while a folder could not be read or has no figure yet.
        partial:
          length(measured) < length(paths) or
            Enum.any?(paths, &match?(%{partial: true}, assigns.sizes[&1]))
      )

    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself)}>
      <.overlay
        name="workspaces"
        open={@open}
        target={@myself}
        title="Workspaces"
        icon="hero-folder-open"
        close_label="Close workspaces"
        panel_class="workspaces-panel"
      >
        <:summary>
          <span :if={@loading}>Reading the workspaces</span><span :if={@failed}>The workspaces could not be read</span><span :if={
            !@loading and !@failed
          }>{count_label(length(@entries))}</span><span :if={@any_measured} id="workspaces-total">, {if(
            @partial,
            do: "at least "
          )}{size_label(@total)} in all</span><span
            :if={@pending > 0}
            id="workspaces-pending"
          >, {@pending} still measuring</span>
        </:summary>
        <:tools>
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
        </:tools>
        <:head>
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
        </:head>

        <p id="workspaces-status" role="status" class="mb-2 text-sm text-ink-muted empty:hidden">
          {@said}
        </p>
        <p
          :if={@loading}
          id="workspaces-loading"
          role="status"
          class="flex items-center gap-2 text-sm text-ink-muted"
        >
          <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
          <span>Reading the workspaces…</span>
        </p>
        <p :if={@failed} id="workspaces-failed" role="alert" class="text-sm text-ink-muted">
          The list of workspaces could not be read. Try again with the refresh button.
        </p>
        <p
          :if={@entries == [] and !@loading and !@failed}
          id="workspaces-empty"
          class="text-sm text-ink-muted"
        >
          No workspaces yet. They appear here once a repository is listed or a task has
          somewhere to work.
        </p>

        <ul :if={@entries != []} id="workspaces-list" class="workspaces-list">
          <.row
            :for={entry <- @sorted}
            entry={entry}
            editor={@editor}
            sizes={@sizes}
            measuring={@measuring}
            expanded={MapSet.member?(@expanded, entry.id)}
            page={page(assigns, entry.id)}
            removal={@removal}
            target={@myself}
          />
        </ul>
      </.overlay>
    </div>
    """
  end

  defp count_label(1), do: "1 workspace"
  defp count_label(n), do: "#{n} workspaces"

  attr :entry, :map, required: true
  attr :editor, :boolean, required: true
  attr :sizes, :map, required: true
  attr :measuring, :any, required: true, doc: "the set of paths being measured"
  attr :expanded, :boolean, default: false
  attr :target, :any, default: nil
  attr :page, :integer, default: 0, doc: "for a group, the page of children on show (from 0)"
  attr :nested, :boolean, default: false, doc: "a child, under its repository or group"
  attr :removal, :map, default: nil, doc: "the removal that is asked about, of whichever row"

  # One workspace, in a grid of two lines: its name, its kind and its git
  # facts with its size and the VS Code and terminal buttons on the right, and under
  # them the disclosure button of a repository or the scratch group, a
  # repository's sizes in parts, the task that used it and its path, which
  # wrap onto more lines only when the row is too narrow. A child's kind
  # and lane, when they are what its group holds anyway, go to screen
  # readers only. A group's children are in a list of their own under it.
  defp row(assigns) do
    entry = assigns.entry
    group? = entry.children != []
    git = if entry.mode || entry.branch, do: git_words(entry, assigns.nested), else: ""

    assigns =
      assign(assigns,
        group?: group?,
        code: assigns.editor && Joseph.Editor.link_for(entry),
        terminal: terminal_command(entry),
        total: group? && Overview.total(entry, assigns.sizes),
        size: assigns.sizes[entry.path],
        own_measuring: is_binary(entry.path) and MapSet.member?(assigns.measuring, entry.path),
        archived: match?(%{status: "archived"}, entry.task),
        git: git,
        path: entry.path || entry[:root],
        usual: assigns.nested and entry.kind in [:worktree, :scratch]
      )

    ~H"""
    <li id={"workspace-#{@entry.id}"} data-kind={@entry.kind} class="workspaces-item">
      <div
        class={[
          "workspaces-row",
          (@code || @terminal) && "workspaces-row-code",
          if(@archived, do: "workspaces-row-archived", else: "glass-solid")
        ]}
        data-archived={@archived}
      >
        <span
          class={["workspaces-icon", @entry.icon && "workspaces-icon-own"]}
          aria-hidden="true"
          title={kind_title(@entry.kind)}
        >
          <.workspace_icon
            id={"workspace-#{@entry.id}-icon"}
            src={@entry.icon}
            fallback={kind_icon(@entry.kind)}
            class={if(@entry.icon, do: "size-5", else: "size-4")}
          />
        </span>
        <div class="workspaces-head">
          <span
            id={"workspace-#{@entry.id}-name"}
            class={["workspaces-name", @archived && "text-ink-muted"]}
            title={@path}
          >
            {@entry.name}
          </span>
          <span
            :if={@usual}
            id={"workspace-#{@entry.id}-type"}
            class="sr-only"
          >
            {kind_label(@entry.kind)}
          </span>
          <span
            :if={!@usual}
            id={"workspace-#{@entry.id}-type"}
            class="glass-chip workspaces-chip"
            data-tone={kind_tone(@entry.kind)}
            title={kind_title(@entry.kind)}
          >
            {kind_label(@entry.kind)}
          </span>
        </div>
        <span :if={@git != ""} id={"workspace-#{@entry.id}-git"} class="workspaces-git">
          {@git}
        </span>
        <div id={"workspace-#{@entry.id}-size"} class="workspaces-size" aria-live="off">
          <.size_cell :if={!@group?} size={@size} measuring={@own_measuring} />
          <.total_cell
            :if={@group?}
            total={@total}
            measuring={Enum.any?(Overview.paths(@entry), &MapSet.member?(@measuring, &1))}
          />
        </div>
        <div class="workspaces-meta">
          <button
            :if={@group?}
            type="button"
            id={"workspace-#{@entry.id}-toggle"}
            aria-expanded={to_string(@expanded)}
            aria-controls={@expanded && "workspace-#{@entry.id}-children"}
            phx-click={JS.push("expand", value: %{id: @entry.id}, target: @target)}
            class="glass-btn glass-btn-quiet workspaces-disclosure"
          >
            <.icon name="hero-chevron-right" class="workspaces-chevron size-3.5" />
            <span>{children_label(@entry)}</span>
          </button>
          <span
            :if={@group? and @entry.kind == :repo}
            id={"workspace-#{@entry.id}-sizes"}
            class="text-ink-muted"
          >
            {parts_line(@entry, @total)}
          </span>
          <span :if={@entry.task} id={"workspace-#{@entry.id}-task"} class="workspaces-task">
            <span class={["workspaces-task-word", @nested && "sr-only"]}>{task_word(@entry)}</span>
            <.link
              navigate={~p"/sessions/#{@entry.task.id}"}
              id={"workspace-#{@entry.id}-task-link"}
              title={@entry.task.name || "Untitled task"}
              class="workspaces-task-link"
            >{@entry.task.name || "Untitled task"}</.link>
            <.status status={@entry.task.status} />
            <span :if={@entry.tasks > 1} class="shrink-0 text-ink-muted">
              and {@entry.tasks - 1} earlier
            </span>
          </span>
          <span :if={@path} id={"workspace-#{@entry.id}-path"} class="workspaces-path" title={@path}>
            <span dir="ltr">{@path}</span>
          </span>
          <button
            :if={@entry.kept}
            type="button"
            id={"workspace-#{@entry.id}-remove"}
            aria-label={"Remove #{@entry.name}"}
            title={
              if removing?(@removal),
                do: "Wait until the removal that is running has finished",
                else: "The task is over and the server kept its repository"
            }
            disabled={removing?(@removal)}
            aria-expanded={to_string(@removal != nil and @removal.id == @entry.id)}
            phx-click={JS.push("removal", value: %{id: @entry.id}, target: @target)}
            class="glass-btn glass-btn-quiet workspaces-disclosure"
          >
            <.icon name="hero-trash" class="size-3.5" /><span>Remove…</span>
          </button>
        </div>
        <div :if={@code || @terminal} class="workspaces-code">
          <.code_link id={"workspace-#{@entry.id}-code"} href={@code} name={@entry.name} icon_only />
          <.terminal_button
            id={"workspace-#{@entry.id}-terminal"}
            command={@terminal}
            name={@entry.name}
          />
        </div>
      </div>
      <.removal
        :if={@entry.kept and @removal != nil and @removal.id == @entry.id}
        entry={@entry}
        removal={@removal}
        target={@target}
      />
      <ul
        :if={@group? and @expanded}
        id={"workspace-#{@entry.id}-children"}
        aria-label={"#{children_label(@entry)} of #{@entry.name}"}
        class="workspaces-children"
      >
        <.row
          :for={child <- page_children(@entry, @page)}
          entry={child}
          editor={@editor}
          sizes={@sizes}
          measuring={@measuring}
          removal={@removal}
          target={@target}
          nested
        />
      </ul>
      <.pager :if={@group? and @expanded} entry={@entry} page={@page} target={@target} />
    </li>
    """
  end

  attr :entry, :map, required: true
  attr :removal, :map, required: true
  attr :target, :any, required: true

  # What goes with a repository that the server kept, and the button that
  # deletes it.
  defp removal(assigns) do
    ~H"""
    <div
      id={"workspace-#{@entry.id}-removal"}
      role="group"
      aria-label={"Remove #{@entry.name}"}
      aria-live="polite"
      class="workspaces-removal glass-solid"
    >
      <p :if={@removal.loss == nil}>Looking at what would be lost…</p>
      <div
        :if={@removal.loss != nil}
        id={"workspace-#{@entry.id}-loss"}
        class="grid gap-1.5 wrap-anywhere"
      >
        <p :if={@removal.changed} class="font-medium">
          The repository has changed since you looked. Nothing was removed.
        </p>
        <p :if={@removal.loss.lost == [] and @removal.loss.unread == []}>
          The server found nothing in it that would be lost, apart from files that a
          .gitignore names.
        </p>
        <p :if={@removal.loss.lost != []} class="font-medium">This would be lost for good:</p>
        <ul :if={@removal.loss.lost != []} class="list-disc pl-5">
          <li :for={{what, names} <- @removal.loss.lost}>
            {what}{if names != [], do: " (#{length(names)})"}
            <ul :if={names != []} class="max-h-48 list-[circle] overflow-y-auto pl-5" tabindex="0">
              <li :for={name <- names}>{name}</li>
            </ul>
          </li>
          <li>files that a .gitignore names</li>
        </ul>
        <div :if={@removal.loss.unread != []} id={"workspace-#{@entry.id}-unread"}>
          <p class="font-medium">
            The server could not read all of the repository, so more could be lost than it can say:
          </p>
          <ul class="list-disc pl-5">
            <li :for={what <- @removal.loss.unread}>{what}</li>
          </ul>
        </div>
        <p :if={@removal.loss.ref} class="text-ink-muted">
          The commits on its branch stay in the listed checkout, under {@removal.loss.ref}.
        </p>
        <p :if={!@removal.loss.ref} class="text-ink-muted">
          The server cannot say that the commits on its branch are anywhere else.
        </p>
      </div>
      <div class="mt-2 flex flex-wrap justify-end gap-2">
        <button
          type="button"
          id={"workspace-#{@entry.id}-keep"}
          disabled={removing?(@removal)}
          phx-click={JS.push("keep", target: @target)}
          class="glass-btn glass-btn-quiet"
        >
          Keep it
        </button>
        <button
          :if={@removal.loss != nil and @removal.loss.unread != [] and not @removal.unknown}
          type="button"
          id={"workspace-#{@entry.id}-unknown"}
          phx-click={JS.push("unknown", value: %{id: @entry.id}, target: @target)}
          class="glass-btn glass-btn-quiet"
        >
          Go on without knowing
        </button>
        <button
          :if={@removal.loss != nil and (@removal.loss.unread == [] or @removal.unknown)}
          type="button"
          id={"workspace-#{@entry.id}-discard"}
          disabled={@removal.busy}
          phx-click={JS.push("remove", value: %{id: @entry.id}, target: @target)}
          class="glass-btn glass-btn-danger"
        >
          Remove for good
        </button>
      </div>
    </div>
    """
  end

  # The SSH command for the terminal button, on the rows that have a
  # folder of their own: the ones the editor opens, whether or not the
  # server has an editor.
  defp terminal_command(entry) do
    if Joseph.Editor.link_for(entry) && is_binary(entry.path),
      do: Joseph.Workspaces.SshCommand.command(entry.path)
  end

  attr :entry, :map, required: true
  attr :page, :integer, required: true
  attr :target, :any, required: true

  # Previous and Next under a group whose children fill more than one
  # page, with the range on show. Only that page is drawn and measured, so
  # a repository with two hundred worktrees costs what one with ten does.
  # A button at the end of the list stays focusable and says so with
  # aria-disabled, so the focus is not lost when the last page is reached.
  defp pager(assigns) do
    count = length(assigns.entry.children)
    first = assigns.page * @page_size

    assigns =
      assign(assigns,
        count: count,
        from: first + 1,
        to: min(first + @page_size, count),
        first?: assigns.page == 0,
        last?: first + @page_size >= count,
        noun: children_noun(assigns.entry)
      )

    ~H"""
    <nav
      :if={@count > page_size()}
      id={"workspace-#{@entry.id}-pager"}
      aria-label={"Pages of #{@noun} of #{@entry.name}"}
      class="workspaces-pager"
    >
      <button
        type="button"
        id={"workspace-#{@entry.id}-previous"}
        aria-label={"Previous #{page_size()} #{@noun} of #{@entry.name}"}
        aria-disabled={to_string(@first?)}
        phx-click={
          !@first? && JS.push("page", value: %{id: @entry.id, to: "previous"}, target: @target)
        }
        class="glass-btn glass-btn-quiet workspaces-page"
      >
        <.icon name="hero-chevron-left" class="size-4" /><span>Previous</span>
      </button>
      <p id={"workspace-#{@entry.id}-range"} aria-live="polite" class="tabular-nums">
        {range_label(@from, @to, @count)}
      </p>
      <button
        type="button"
        id={"workspace-#{@entry.id}-next"}
        aria-label={"Next #{page_size()} #{@noun} of #{@entry.name}"}
        aria-disabled={to_string(@last?)}
        phx-click={!@last? && JS.push("page", value: %{id: @entry.id, to: "next"}, target: @target)}
        class="glass-btn glass-btn-quiet workspaces-page"
      >
        <span>Next</span><.icon name="hero-chevron-right" class="size-4" />
      </button>
    </nav>
    """
  end

  @doc false
  # "11–20 of 178", or "21 of 21" for a page of one.
  def range_label(n, n, count), do: "#{n} of #{count}"
  def range_label(from, to, count), do: "#{from}–#{to} of #{count}"

  defp children_noun(%{kind: :scratch_areas}), do: "folders"
  defp children_noun(_entry), do: "worktrees"

  attr :total, :map, required: true
  attr :measuring, :boolean, required: true

  # A parent's size: its own folder and its children's, as far as they
  # are measured, and "at least" until all are.
  defp total_cell(%{total: %{bytes: bytes}} = assigns) when is_integer(bytes) do
    assigns = assign(assigns, :whole, whole?(assigns.total))

    ~H"""
    <span
      class={["tabular-nums", @measuring && "opacity-60"]}
      title={total_title(@total)}
    >
      <span :if={!@whole} class="text-ink-muted">at least </span>{size_label(@total.bytes)}
    </span>
    <span :if={@measuring} class="sr-only">, measuring</span>
    """
  end

  defp total_cell(%{measuring: true}), do: size_cell(%{size: nil, measuring: true})

  defp total_cell(assigns) do
    ~H"""
    <span class="text-ink-muted" title="Measured when shown">
      <span aria-hidden="true">–</span><span class="sr-only">Not measured yet</span>
    </span>
    """
  end

  defp whole?(total), do: total.measured == total.of and not total.partial

  defp total_title(%{measured: n, of: n, partial: false}), do: "Size on disk, every folder in it"

  defp total_title(%{partial: true}),
    do: "Some folders could not be read or are not measured yet, so the size is at least this"

  defp total_title(%{measured: measured, of: of}),
    do: "Size on disk of the #{measured} of #{of} folders measured so far"

  @doc false
  # A repository's size in its parts: "Checkout 120 MB · worktrees 2.3 GB
  # (40 of 190 measured)". How many worktrees there are is on the
  # disclosure button just before it.
  def parts_line(entry, total) do
    count = length(entry.children)

    checkout =
      if is_integer(total.own),
        do: "Checkout #{size_label(total.own)}",
        else: "Checkout not measured yet"

    worktrees =
      cond do
        total.children == nil ->
          "#{worktrees_word(count)} not measured yet"

        total.children_measured < count ->
          "#{worktrees_word(count)} #{size_label(total.children)} " <>
            "(#{total.children_measured} of #{count} measured)"

        true ->
          "#{worktrees_word(count)} #{size_label(total.children)}"
      end

    checkout <> " · " <> worktrees
  end

  defp worktrees_word(1), do: "worktree"
  defp worktrees_word(_n), do: "worktrees"

  defp worktree_count(1), do: "1 worktree"
  defp worktree_count(n), do: "#{n} worktrees"

  defp children_label(%{kind: :scratch_areas, children: children}) do
    case length(children) do
      1 -> "1 folder"
      n -> "#{n} folders"
    end
  end

  defp children_label(%{children: children}), do: worktree_count(length(children))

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
  defp kind_label(:scratch_areas), do: "scratch"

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

  defp kind_title(:scratch_areas),
    do: "Every task's scratch area, and the private folders of tasks with no workspace"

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
  defp kind_icon(:scratch_areas), do: "hero-beaker"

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

  defp git_words(entry, true), do: nested_git_line(entry)
  defp git_words(entry, false), do: git_line(entry)

  @doc false
  # Under its repository, a worktree's line leaves out the repository and
  # its git mode, which the parent row gives, and the branch lane, which
  # every worktree is on: an old clone's direct lane is still said.
  def nested_git_line(entry) do
    [
      entry.lane && not (entry.kind == :worktree and entry.lane == "branch") &&
        "#{entry.lane} lane",
      entry.branch && entry.branch != entry.name && "on #{entry.branch}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp mode_words(%{mode: "mixed", default_lane: lane}),
    do: "git mode mixed (default lane #{lane})"

  defp mode_words(%{mode: mode}), do: "git mode #{mode}"
end
