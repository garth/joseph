defmodule JosephWeb.MemoryLive do
  @moduledoc """
  The Memory page: what Joseph remembers (`Joseph.Memory`), for itself and
  for each repository. It lists the memories of one scope by type, shows
  one, edits it as a whole file, deletes it (with its line in the index),
  and imports a Claude Code memory folder.

  The scope and the file shown are in the address (`?scope=repo:joseph`,
  `&file=user-profile.md`). A scope holds a few hundred files at most, so
  the lists are plain assigns, read again whenever the memory changes.
  """

  use JosephWeb, :live_view

  alias Joseph.Memory

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Joseph.PubSub, Memory.topic())

    {:ok,
     socket
     |> assign(:page_title, "Memory")
     |> assign(:editing, nil)
     |> assign(:import_form, to_form(%{"folder" => ""}, as: :import))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = Memory.from_key(params["scope"] || "") || :joseph
    file = params["file"]
    file = if is_binary(file) and Memory.file_name?(file), do: file

    {:noreply,
     socket
     |> assign(scope: scope, file: file, editing: nil)
     |> load()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:memory}>
      <div class="mx-auto max-w-2xl space-y-6">
        <div class="glass glass-card p-5">
          <h1 class="text-lg font-bold tracking-tight">Memory</h1>
          <p class="mt-1 text-sm text-ink-muted">
            What Joseph has learnt about you and your repositories. Joseph saves and changes
            these itself and tells you when it does. Each memory is a Markdown file in the vault,
            so you can also change them there. A repository's memory is given to every task on
            that repository.
          </p>
          <p :if={!@enabled} id="memory-off" class="mt-3 text-sm text-warning">
            Memory is off, so neither Joseph nor tasks see it. Turn it on in <.link
              navigate={~p"/settings"}
              class="underline"
            >Settings</.link>.
          </p>
          <nav id="memory-scopes" class="mt-4 flex flex-wrap gap-2" aria-label="Whose memory">
            <.link
              :for={scope <- @scopes}
              patch={memory_path(scope, nil)}
              id={"scope-#{Memory.key(scope) |> String.replace(":", "-")}"}
              aria-current={if scope == @scope, do: "page"}
              class={[
                "glass-btn text-sm",
                scope == @scope && "glass-btn-primary"
              ]}
            >
              {Memory.label(scope)}
            </.link>
          </nav>
        </div>

        <section :if={@file} id="memory-file" class="glass glass-card p-5">
          <div class="flex flex-wrap items-start gap-2">
            <h2 class="min-w-0 flex-1 truncate font-mono text-sm font-semibold">{@file}</h2>
            <.action :if={!@editing} id="memory-edit" phx-click="edit">Edit</.action>
            <.action
              :if={!@editing}
              id="memory-delete"
              variant="danger"
              phx-click="delete"
              data-confirm={"Delete #{@file} from #{Memory.label(@scope)}'s memory?"}
            >
              Delete
            </.action>
            <.link patch={memory_path(@scope, nil)} id="memory-close" class="glass-btn">Close</.link>
          </div>
          <%= cond do %>
            <% @editing -> %>
              <.form
                for={@editing}
                id="memory-edit-form"
                phx-submit="save"
                class="mt-3 space-y-3"
              >
                <textarea
                  id="memory-edit-content"
                  name={@editing[:content].name}
                  rows="16"
                  spellcheck="false"
                  class="glass-input w-full font-mono text-xs"
                >{Phoenix.HTML.Form.normalize_value("textarea", @editing[:content].value)}</textarea>
                <div class="flex flex-wrap gap-2">
                  <.action id="memory-save" variant="primary" type="submit">Save</.action>
                  <.action id="memory-cancel" type="button" phx-click="cancel">Cancel</.action>
                </div>
              </.form>
            <% @content -> %>
              <pre
                id="memory-content"
                class="mt-3 overflow-x-auto whitespace-pre-wrap break-words rounded-xl bg-well p-3 font-mono text-xs text-ink"
              >{@content}</pre>
            <% true -> %>
              <p id="memory-missing" class="mt-3 text-sm text-ink-muted">
                There is no such file in this memory.
              </p>
          <% end %>
        </section>

        <section id="memory-index" class="glass glass-card p-5">
          <div class="flex items-center gap-2">
            <h2 class="flex-1 text-sm font-bold">Index</h2>
            <.link
              :if={@index != ""}
              patch={memory_path(@scope, Memory.index_name())}
              id="memory-index-open"
              class="glass-btn text-sm"
            >
              Open
            </.link>
          </div>
          <p class="mt-1 text-sm text-ink-muted">
            <%= if @index == "" do %>
              There is no index yet. Joseph writes one when it saves its first memory here.
            <% else %>
              {index_lines(@index)} in MEMORY.md. Its first 200 lines go into {if @scope == :joseph,
                do: "Joseph's",
                else: "every task's"} instructions.
            <% end %>
          </p>
        </section>

        <section
          :for={{type, title, entries} <- @groups}
          id={"memory-type-#{type}"}
          class="glass glass-card p-5"
        >
          <h2 class="text-sm font-bold">{title}</h2>
          <ul class="mt-2 divide-y divide-rim">
            <li
              :for={m <- entries}
              id={"memory-entry-#{dom_id(m.file)}"}
              class="py-2.5"
            >
              <.link patch={memory_path(@scope, m.file)} class="group block">
                <p class="flex flex-wrap items-center gap-2 text-sm font-semibold group-hover:underline">
                  <span class="truncate">{m.name || m.file}</span>
                  <span :if={m.source} class="glass-chip" data-tone="info">{m.source}</span>
                  <span :if={!m.indexed} class="glass-chip" data-tone="warning">not in index</span>
                  <span :if={m.problem} class="glass-chip" data-tone="danger">problem</span>
                </p>
                <p :if={m.description} class="mt-0.5 text-sm text-ink-muted">{m.description}</p>
                <p :if={m.problem} class="mt-0.5 text-xs text-error">{m.problem}</p>
                <p class="mt-0.5 font-mono text-xs text-ink-faint">
                  {m.file}<span :if={m.modified}> · changed {m.modified}</span>
                </p>
              </.link>
            </li>
          </ul>
        </section>

        <p
          :if={@groups == []}
          id="memory-empty"
          class="glass glass-card p-5 text-sm text-ink-muted"
        >
          {if @scope == :joseph,
            do: "Joseph remembers nothing yet.",
            else: "Joseph has kept nothing about #{Memory.label(@scope)} yet."}
        </p>

        <section id="memory-import" class="glass glass-card p-5">
          <h2 class="text-sm font-bold">Import from Claude Code</h2>
          <p class="mt-1 text-sm text-ink-muted">
            Copies the memories in one of Claude Code's memory folders into {if @scope == :joseph,
              do: "Joseph's memory",
              else: "the memory of #{Memory.label(@scope)}"},
            and adds a line to the index for each one. Memories whose names are already here,
            and any that look like they hold a secret, are skipped. The folder is not changed.
          </p>
          <%= if @folders == [] do %>
            <p id="memory-import-none" class="mt-3 text-sm text-ink-muted">
              No Claude Code memory folder with memories in it was found.
            </p>
          <% else %>
            <.form
              for={@import_form}
              id="memory-import-form"
              phx-submit="import"
              class="mt-3 flex flex-wrap items-end gap-2"
            >
              <div class="min-w-0 flex-[1_1_16rem]">
                <label for="memory-import-folder" class="block text-xs text-ink-muted">
                  Folder
                </label>
                <select
                  id="memory-import-folder"
                  name={@import_form[:folder].name}
                  class="glass-input mt-1"
                >
                  <option :for={folder <- @folders} value={folder.path}>
                    {folder.project} ({folder.count})
                  </option>
                </select>
              </div>
              <.action
                id="memory-import-run"
                variant="primary"
                type="submit"
                data-confirm={"Import into #{Memory.label(@scope)}'s memory?"}
              >
                Import
              </.action>
            </.form>
          <% end %>
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("edit", _params, socket) do
    case Memory.read(socket.assigns.scope, socket.assigns.file) do
      {:ok, content} ->
        {:noreply, assign(socket, :editing, to_form(%{"content" => content}, as: :memory))}

      _ ->
        {:noreply, put_flash(socket, :error, "That file is no longer there.")}
    end
  end

  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, :editing, nil)}

  def handle_event("save", %{"memory" => %{"content" => content}}, socket) do
    %{scope: scope, file: file} = socket.assigns
    # A browser sends a textarea's line breaks as CRLF.
    content = String.replace(content, "\r\n", "\n")

    case Memory.write(scope, file, content) do
      {:ok, _} ->
        {:noreply,
         socket |> put_flash(:info, "Saved #{file}.") |> assign(:editing, nil) |> load()}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:editing, to_form(%{"content" => content}, as: :memory))
         |> put_flash(:error, "Not saved: " <> refusal(reason))}
    end
  end

  def handle_event("delete", _params, socket) do
    %{scope: scope, file: file} = socket.assigns

    case Memory.delete(scope, file, unindex: true) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Deleted #{file}.")
         |> push_patch(to: memory_path(scope, nil))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Not deleted: " <> refusal(reason))}
    end
  end

  def handle_event("import", %{"import" => %{"folder" => folder}}, socket) do
    scope = socket.assigns.scope

    # Only a folder the page offered can be imported.
    if Enum.any?(Memory.claude_code_folders(), &(&1.path == folder)) do
      case Memory.import_folder(folder, scope) do
        {:ok, %{imported: imported, skipped: skipped}} ->
          {:noreply, socket |> put_flash(:info, imported_words(imported, skipped)) |> load()}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Nothing imported: " <> refusal(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "That folder cannot be imported.")}
    end
  end

  @impl true
  def handle_info({:memory_changed, _scope}, socket) do
    # An edit in progress keeps what has been typed.
    {:noreply, load(socket)}
  end

  defp load(socket) do
    %{scope: scope, file: file} = socket.assigns
    memories = Memory.list(scope)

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
    groups = if others == [], do: groups, else: groups ++ [{"other", "Without a type", others}]

    content =
      case file && Memory.read(scope, file) do
        {:ok, content} -> content
        _ -> nil
      end

    socket
    |> assign(:enabled, Memory.enabled?())
    |> assign(:scopes, Memory.scopes())
    |> assign(:groups, groups)
    |> assign(:index, Memory.index(scope))
    |> assign(:content, content)
    |> assign(:folders, Memory.claude_code_folders())
  end

  defp memory_path(scope, nil), do: ~p"/memory?#{[scope: Memory.key(scope)]}"
  defp memory_path(scope, file), do: ~p"/memory?#{[scope: Memory.key(scope), file: file]}"

  defp dom_id(file), do: String.replace(file, ~r/[^A-Za-z0-9_-]/, "-")

  defp index_lines(index) do
    case index |> String.trim() |> String.split("\n") |> length() do
      1 -> "One line"
      n -> "#{n} lines"
    end
  end

  defp imported_words([], []), do: "There was nothing to import."

  defp imported_words(imported, skipped) do
    done =
      case length(imported) do
        0 -> "Nothing was imported."
        1 -> "Imported 1 memory."
        n -> "Imported #{n} memories."
      end

    case skipped do
      [] ->
        done

      _ ->
        done <>
          " Skipped " <>
          Enum.map_join(skipped, "; ", fn {file, why} -> "#{file}: #{why}" end) <> "."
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
