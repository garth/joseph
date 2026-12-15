defmodule JosephWeb.MemoryComponent do
  @moduledoc """
  The memory button in the header and the overlay it opens: what Joseph
  remembers (`Joseph.Memory`), for itself or for one repository. The list
  shows a scope's memories by type, each with its name, description,
  source and any problem, and the index's length. Choosing one, or the
  index, opens it in the overlay's detail view, which shows the file and
  edits it as a whole file or deletes it (with its line in the index).

  The button and the overlay are `JosephWeb.OverlayComponents.overlay/1`,
  the same as the workspaces and history overlays'. Below the `sm` width
  the phone's menu has a Memory item that opens it. Its DOM ids begin with
  `memories-`, because the settings overlay's Memory section has ids that
  begin with `memory-`.

  The detail view passes `back` to the shell, so Esc, the back button,
  the Android app's Back and a phone's back gesture go to the list. While
  a file is being edited they leave the edit, and what was typed is kept
  as a draft, which comes back when that file is edited again. Saving
  and deleting say what they did in the overlay's status line
  (`#memories-status`).

  The overlay follows changes while it is open: `on_mount/4` attaches
  `JosephWeb.OverlayFeed` to the memory topic, and each change reads the
  list and the shown file again. A file being edited keeps what has been
  typed.

  `on_mount/4`, in the `:device` live_session, opens it when the address
  has `memory=1`, with `memory_scope` for a scope (`repo:<name>`) and
  `memory_file` for a file of it. `/memory`, the page this replaced,
  redirects there (`JosephWeb.RetiredPageController`).
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 3, say: 3]

  alias Joseph.Memory
  alias JosephWeb.OverlayFeed

  @id "memories-menu"

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) and params["memory"] in ["1", "open", "true"] do
      send_update(__MODULE__,
        id: @id,
        open: true,
        scope: params["memory_scope"],
        file: params["memory_file"]
      )
    end

    {:cont,
     OverlayFeed.attach(socket, :memory_overlay,
       topic: Memory.topic(),
       component: __MODULE__,
       id: @id,
       match: fn
         {:memory_changed, _scope} -> {:ok, :memory}
         _other -> :skip
       end
     )}
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       scope: :joseph,
       scopes: [],
       groups: [],
       index: "",
       enabled: true,
       file: nil,
       content: nil,
       editing: nil,
       draft: nil,
       status: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :scope, :file, :changed]))

    socket =
      cond do
        assigns[:open] == true and not socket.assigns.open ->
          open(socket, assigns[:scope], assigns[:file])

        assigns[:changed] && socket.assigns.open ->
          load(socket)

        true ->
          socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket, nil, nil)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event(_event, _params, %{assigns: %{open: false}} = socket),
    do: {:noreply, socket}

  def handle_event("scope", %{"scope" => key}, socket) do
    {:noreply,
     socket |> assign(scope: scope(key), file: nil, editing: nil, status: nil) |> load()}
  end

  def handle_event("show", %{"file" => file}, socket) do
    file = if Memory.file_name?(file), do: file

    {:noreply, socket |> assign(file: file, editing: nil, status: nil) |> load()}
  end

  # Back from an edit goes to the file, keeping what was typed; back
  # from the file goes to the list.
  # A back sent from a step the overlay has already left is a second
  # press of the same Back (root_attrs/3), and goes no further.
  def handle_event("back", params, socket) do
    %{file: file, editing: editing} = socket.assigns

    cond do
      Map.get(params, "from", back_label(file, editing)) != back_label(file, editing) ->
        {:noreply, socket}

      editing ->
        {:noreply, assign(socket, editing: nil)}

      true ->
        {:noreply, socket |> assign(file: nil, status: nil) |> load()}
    end
  end

  def handle_event("edit", _params, socket) do
    %{scope: scope, file: file, draft: draft} = socket.assigns

    case {draft, Memory.read(scope, file)} do
      {{^scope, ^file, text}, {:ok, _content}} ->
        {:noreply,
         socket
         |> assign(:editing, edit_form(text))
         |> say(:info, "Your unsaved changes are back.")}

      {_draft, {:ok, content}} ->
        {:noreply, socket |> assign(editing: edit_form(content), status: nil)}

      _gone ->
        {:noreply, socket |> load() |> say(:error, "#{file} is no longer there.")}
    end
  end

  def handle_event("draft", %{"memory" => %{"content" => content}}, socket) do
    %{scope: scope, file: file} = socket.assigns

    {:noreply, assign(socket, editing: edit_form(content), draft: {scope, file, crlf(content)})}
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, assign(socket, editing: nil, draft: nil, status: nil)}

  def handle_event("save", %{"memory" => %{"content" => content}}, socket) do
    %{scope: scope, file: file} = socket.assigns
    content = crlf(content)

    case Memory.write(scope, file, content) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(editing: nil, draft: nil)
         |> load()
         |> say(:info, "Saved #{file}.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(editing: edit_form(content), draft: {scope, file, content})
         |> say(:error, "Not saved: " <> refusal(reason))}
    end
  end

  def handle_event("delete", _params, socket) do
    %{scope: scope, file: file} = socket.assigns

    case Memory.delete(scope, file, unindex: true) do
      :ok ->
        {:noreply,
         socket
         |> assign(file: nil, editing: nil, draft: nil)
         |> load()
         |> say(:info, "Deleted #{file}.")}

      {:error, reason} ->
        {:noreply, say(socket, :error, "Not deleted: " <> refusal(reason))}
    end
  end

  defp open(socket, key, file) do
    file = if is_binary(file) and Memory.file_name?(file), do: file

    socket
    |> assign(open: true, scope: scope(key), file: file, editing: nil, status: nil)
    |> load()
  end

  defp close(socket) do
    assign(socket,
      open: false,
      groups: [],
      index: "",
      scope: :joseph,
      file: nil,
      content: nil,
      editing: nil,
      status: nil
    )
  end

  # A scope the server knows, or Joseph's own.
  defp scope(key) do
    scope = Memory.from_key(to_string(key))
    if scope in Memory.scopes(), do: scope, else: :joseph
  end

  # Reads the list and the file shown. A file being edited keeps the
  # text in the box.
  defp load(socket) do
    %{scope: scope, file: file} = socket.assigns

    content =
      case file && Memory.read(scope, file) do
        {:ok, content} -> content
        _ -> nil
      end

    assign(socket,
      enabled: Memory.enabled?(),
      scopes: Memory.scopes(),
      groups: scope |> Memory.list() |> groups(),
      index: Memory.index(scope),
      content: content
    )
  end

  defp edit_form(content), do: to_form(%{"content" => content}, as: :memory)

  # A browser sends a textarea's line breaks as CRLF.
  defp crlf(content), do: String.replace(content, "\r\n", "\n")

  @doc """
  The memories of a scope in groups by type, in the order the overlay
  shows them: `{type, title, entries}`, empty groups left out, and those
  with no known type last.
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

  @doc false
  def dom_id(file), do: String.replace(file, ~r/[^A-Za-z0-9_-]/, "-")

  # Where the focus goes back to from a file: its row, or the index's link.
  # The back button's label for the step shown, nil in the list.
  defp back_label(nil, _editing), do: nil
  defp back_label(_file, nil), do: "Back to the list"
  defp back_label(_file, _editing), do: "Stop editing"

  defp row_id(nil), do: nil

  defp row_id(file) do
    if file == Memory.index_name(),
      do: "memories-index-open",
      else: "memories-entry-#{dom_id(file)}-link"
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        count: Enum.sum(for {_, _, e} <- assigns.groups, do: length(e)),
        whose:
          if(assigns.scope == :joseph,
            do: "Joseph's memory",
            else: "the memory of #{Memory.label(assigns.scope)}"
          )
      )

    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself, back_label(@file, @editing))}>
      <.overlay
        name="memories"
        open={@open}
        target={@myself}
        title="Memory"
        icon="hero-light-bulb"
        close_label="Close memory"
        panel_class="memories-panel"
        back={back_label(@file, @editing)}
        back_focus={row_id(@file)}
        status={@status}
      >
        <:summary>
          <%= if @file do %>
            {@file} in {@whose}
          <% else %>
            {count_label(@count)} {if @scope == :joseph,
              do: "of Joseph's own",
              else: "about #{Memory.label(@scope)}"}
          <% end %>
        </:summary>
        <:head>
          <nav
            :if={!@file and length(@scopes) > 1}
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

        <%= if @file do %>
          <.detail
            file={@file}
            content={@content}
            editing={@editing}
            whose={@whose}
            scope={@scope}
            myself={@myself}
          />
        <% else %>
          <.memory_list
            groups={@groups}
            index={@index}
            enabled={@enabled}
            scope={@scope}
            myself={@myself}
          />
        <% end %>
      </.overlay>
    </div>
    """
  end

  attr :groups, :list, required: true
  attr :index, :string, required: true
  attr :enabled, :boolean, required: true
  attr :scope, :any, required: true
  attr :myself, :any, required: true

  defp memory_list(assigns) do
    ~H"""
    <div id="memories-list" class="space-y-4">
      <p :if={!@enabled} id="memories-off" class="px-1 text-sm text-warning">
        Memory is off, so neither Joseph nor tasks see it. Turn it on in <button
          type="button"
          id="memories-settings"
          phx-click={JS.push("close", target: @myself) |> JS.push("open", target: "#settings-menu")}
          class="underline"
        >Settings</button>.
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
            <button
              type="button"
              id={"memories-entry-#{dom_id(m.file)}-link"}
              phx-click={JS.push("show", value: %{file: m.file}, target: @myself)}
              class="overlay-row glass-solid group w-full text-left"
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
            </button>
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

      <p id="memories-index" class="px-1 text-xs text-ink-muted">
        <%= if @index == "" do %>
          No index yet. Joseph writes one when it saves its first memory here.
        <% else %>
          <button
            type="button"
            id="memories-index-open"
            phx-click={JS.push("show", value: %{file: Memory.index_name()}, target: @myself)}
            class="font-mono text-primary underline-offset-2 hover:underline"
          >
            MEMORY.md
          </button>
          has {index_lines(@index)}. Its first 200 lines go into {if @scope == :joseph,
            do: "Joseph's",
            else: "every task's"} instructions.
        <% end %>
      </p>
    </div>
    """
  end

  attr :file, :string, required: true
  attr :content, :string, default: nil
  attr :editing, :any, default: nil
  attr :whose, :string, required: true
  attr :scope, :any, required: true
  attr :myself, :any, required: true

  defp detail(assigns) do
    ~H"""
    <section id="memories-file" aria-labelledby="memories-file-name" class="space-y-3">
      <div class="flex flex-wrap items-center gap-2 px-1">
        <h3
          id="memories-file-name"
          class="min-w-0 flex-1 font-mono text-sm font-semibold [overflow-wrap:anywhere]"
        >
          {@file}
        </h3>
        <.action
          :if={@content && !@editing}
          id="memories-edit"
          phx-click="edit"
          phx-target={@myself}
        >
          Edit
        </.action>
        <.action
          :if={@content && !@editing}
          id="memories-delete"
          variant="danger"
          phx-click="delete"
          phx-target={@myself}
          data-confirm={"Delete #{@file} from #{@whose}?"}
          data-confirm-action="Delete"
          data-confirm-tone="danger"
        >
          Delete
        </.action>
      </div>
      <%= cond do %>
        <% @editing -> %>
          <.form
            for={@editing}
            id="memories-edit-form"
            phx-change="draft"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-3"
          >
            <label for="memories-edit-content" class="sr-only">The whole file</label>
            <textarea
              id="memories-edit-content"
              name={@editing[:content].name}
              rows="16"
              spellcheck="false"
              phx-debounce="300"
              phx-mounted={JS.focus()}
              class="glass-input w-full font-mono text-xs"
            >{Phoenix.HTML.Form.normalize_value("textarea", @editing[:content].value)}</textarea>
            <div class="flex flex-wrap gap-2">
              <.action id="memories-save" variant="primary" type="submit">Save</.action>
              <.action id="memories-cancel" type="button" phx-click="cancel" phx-target={@myself}>
                Cancel
              </.action>
            </div>
          </.form>
        <% @content -> %>
          <pre
            id="memories-content"
            class="overflow-x-auto whitespace-pre-wrap break-words rounded-xl bg-well p-3 font-mono text-xs text-ink"
          >{@content}</pre>
        <% true -> %>
          <p id="memories-missing" class="overlay-row glass-solid text-sm text-ink-muted">
            {@file} is not in {@whose}.
          </p>
      <% end %>
    </section>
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

  defp refusal({:invalid_memory, _file, problem}), do: problem
  defp refusal(:secret), do: "it looks like it holds a password, token or key."
  defp refusal({:too_large, _file, limit}), do: "it is over #{limit} bytes."
  defp refusal({:too_many, limit}), do: "this memory already holds #{limit} files."
  defp refusal({:no_such_file, file}), do: "#{file} is no longer there."
  defp refusal({:unknown_repo, name}), do: "no repository called #{name} is configured."
  defp refusal(:not_text), do: "it is not text."
  defp refusal(other), do: inspect(other)
end
