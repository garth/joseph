defmodule JosephWeb.AttachmentComponents do
  @moduledoc """
  What attaching files looks like, on the dashboard and the session page:
  the button, the list of files waiting to be sent, and the files on a
  message that has been sent. `JosephWeb.AttachmentUploads` does the work
  behind them, and the `Attach` hook (`assets/js/attachments.js`) opens the
  file chooser and takes pastes.

  A message box gets them like this:

    * `attach_form/1` anywhere outside the message's own form. It holds
      the file input, out of sight;
    * `attach_button/1` beside the box, or inside its outline with
      `inline`;
    * `pending_attachments/1` as the first thing inside the message's form,
      which needs `flex-wrap`, with `data-has-attachments` on the form
      while `@uploads.attachments.entries` is not empty;
    * `phx-drop-target={@uploads.attachments.ref}` and the class
      `attach-drop` on whatever files may be dropped on.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]

  alias Joseph.Attachments
  alias JosephWeb.AttachmentUploads

  @doc """
  The form that holds the file input. It is apart from the message's form,
  so that a change in it tells the server about the files and nothing
  else. Nobody sees it or reaches it with the keyboard: `attach_button/1`
  opens it. `box` is the id of the message box, whose pastes of files it
  takes.
  """
  attr :id, :string, required: true
  attr :upload, :any, required: true
  attr :box, :string, required: true

  def attach_form(assigns) do
    ~H"""
    <form
      id={@id}
      phx-change="attach"
      phx-submit="attach"
      phx-hook="Attach"
      data-box={@box}
      data-upload={@upload.name}
      aria-hidden="true"
      class="sr-only"
    >
      <.live_file_input upload={@upload} tabindex="-1" />
    </form>
    """
  end

  @doc """
  The button that opens the file chooser of the `attach_form/1` named by
  `for`. Beside the box it is 44 pixels each way, for a finger, and takes
  no more room in its row than a 40 pixel one. With `inline` it sits inside
  the box's outline at 32 pixels, the size of the stash button beside it,
  so that the box keeps its height and the text gets the width.
  """
  attr :id, :string, required: true
  attr :for, :string, required: true
  attr :inline, :boolean, default: false
  attr :class, :any, default: nil

  def attach_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      data-attach={@for}
      aria-label="Attach files"
      title="Attach files"
      class={[
        "grid shrink-0 cursor-pointer place-items-center rounded-full text-ink-muted transition",
        "hover:bg-fill hover:text-ink active:scale-[0.95] focus-visible:outline-2",
        "focus-visible:outline-primary",
        if(@inline,
          do: "my-1 me-1 size-8 focus-visible:outline-offset-1",
          else: "-my-0.5 size-11 focus-visible:outline-offset-2"
        ),
        @class
      ]}
    >
      <.icon name="hero-paper-clip" class="size-5" />
    </button>
    """
  end

  @doc """
  The files waiting to be sent with the message: each with its name, its
  size, how far its upload has got or why it cannot be sent, and a button
  that takes it off again. A picture shows as a small copy of itself, which
  the browser draws from the file it still holds. `unconfirmed` are the
  files of a message that got no answer, which the server has stored: they
  are listed first, and wait for that message to be sent again. `notice`
  is what the server last said about sending them.
  """
  attr :id, :string, required: true
  attr :upload, :any, required: true
  attr :unconfirmed, :list, default: []
  attr :notice, :string, default: nil

  def pending_attachments(assigns) do
    assigns =
      assign(assigns, :count, length(assigns.upload.entries) + length(assigns.unconfirmed))

    ~H"""
    <div :if={@count > 0 or @notice} id={@id} class="basis-full space-y-1.5">
      <ul :if={@count > 0} id={"#{@id}-list"} aria-label="Files to send" class="flex flex-wrap gap-2">
        <li
          :for={file <- @unconfirmed}
          id={"#{@id}-#{file.id}"}
          data-state="unconfirmed"
          class="flex min-w-0 max-w-full items-center gap-2 rounded-xl bg-well py-1 pl-1.5 ring-1 ring-warning/60"
        >
          <span class="grid size-9 shrink-0 place-items-center overflow-hidden rounded-lg bg-(--glass-code) text-ink-muted">
            <img
              :if={Attachments.image?(file.content_type)}
              src={Attachments.url_path(file.id, file.stored_name)}
              alt=""
              class="size-full object-cover"
            />
            <.icon
              :if={not Attachments.image?(file.content_type)}
              name="hero-document"
              class="size-5"
            />
          </span>
          <span class="min-w-0">
            <span class="block max-w-44 truncate text-xs font-medium" title={file.name}>
              {file.name}
            </span>
            <span class="block max-w-44 text-[11px] leading-tight text-ink-muted">
              Waits for the message that got no answer
            </span>
          </span>
          <button
            type="button"
            id={"#{@id}-#{file.id}-remove"}
            phx-click="remove_unconfirmed"
            phx-value-id={file.id}
            aria-label={"Remove #{file.name}"}
            title="Remove"
            class={remove_class()}
          >
            <.icon name="hero-x-mark-mini" class="size-5" />
          </button>
        </li>
        <li
          :for={entry <- @upload.entries}
          id={"#{@id}-#{entry.ref}"}
          data-state={entry_state(@upload, entry)}
          class={[
            "flex min-w-0 max-w-full items-center gap-2 rounded-xl bg-well py-1 pl-1.5",
            "ring-1 transition-colors",
            if(entry_errors(@upload, entry) == [], do: "ring-rim", else: "ring-error/60")
          ]}
        >
          <span class="grid size-9 shrink-0 place-items-center overflow-hidden rounded-lg bg-(--glass-code) text-ink-muted">
            <.live_img_preview
              :if={picture?(entry)}
              entry={entry}
              alt=""
              class="size-full object-cover"
            />
            <.icon :if={not picture?(entry)} name="hero-document" class="size-5" />
          </span>
          <span class="min-w-0">
            <span class="block max-w-44 truncate text-xs font-medium" title={entry.client_name}>
              {entry.client_name}
            </span>
            <span
              :for={error <- entry_errors(@upload, entry)}
              role="alert"
              class="block max-w-44 text-[11px] leading-tight text-error"
            >
              {AttachmentUploads.error_text(error)}
            </span>
            <span
              :if={entry_errors(@upload, entry) == []}
              class="flex items-center gap-1.5 text-[11px] tabular-nums text-ink-muted"
            >
              {Attachments.size_label(entry.client_size)}
              <span
                :if={not entry.done?}
                role="progressbar"
                aria-label={"Uploading #{entry.client_name}"}
                aria-valuemin="0"
                aria-valuemax="100"
                aria-valuenow={entry.progress}
                class="h-1 w-14 overflow-hidden rounded-full bg-(--glass-line)"
              >
                <span
                  class="block h-full rounded-full bg-primary transition-[width] duration-200 motion-reduce:transition-none"
                  style={"width: #{entry.progress}%"}
                ></span>
              </span>
              <span :if={not entry.done?}>{entry.progress}%</span>
            </span>
          </span>
          <button
            type="button"
            id={"#{@id}-#{entry.ref}-remove"}
            phx-click="cancel_attachment"
            phx-value-ref={entry.ref}
            aria-label={"Remove #{entry.client_name}"}
            title="Remove"
            class={remove_class()}
          >
            <.icon name="hero-x-mark-mini" class="size-5" />
          </button>
        </li>
      </ul>
      <p
        :for={error <- upload_errors(@upload)}
        id={"#{@id}-error-#{error}"}
        role="alert"
        class="flex items-center gap-1.5 text-xs text-error"
      >
        <.icon name="hero-exclamation-triangle-mini" class="size-4 shrink-0" />
        {AttachmentUploads.error_text(error)}
      </p>
      <p
        :if={@notice}
        id={"#{@id}-notice"}
        role="alert"
        class="flex items-center gap-1.5 text-xs text-warning"
      >
        <.icon name="hero-exclamation-triangle-mini" class="size-4 shrink-0" />
        {@notice}
      </p>
      <%!-- Read out when the list changes. --%>
      <span id={"#{@id}-status"} role="status" class="sr-only">{count_label(@count)}</span>
    </div>
    """
  end

  defp remove_class do
    [
      "-my-1 grid size-11 shrink-0 cursor-pointer place-items-center rounded-full text-ink-faint",
      "transition hover:text-error active:scale-[0.95] focus-visible:outline-2",
      "focus-visible:-outline-offset-2 focus-visible:outline-primary"
    ]
  end

  defp entry_errors(upload, entry), do: upload_errors(upload, entry)

  defp entry_state(upload, entry) do
    cond do
      entry_errors(upload, entry) != [] -> "error"
      entry.done? -> "ready"
      true -> "uploading"
    end
  end

  # The browser's word for the type is enough to choose how a file looks
  # in the list. The server finds the type for itself when it stores it.
  defp picture?(entry), do: String.starts_with?(entry.client_type || "", "image/")

  defp count_label(0), do: "No files attached."
  defp count_label(1), do: "1 file attached."
  defp count_label(count), do: "#{count} files attached."

  @doc """
  The files that came with a message, as `JosephWeb.AttachmentUploads.views/1`
  gives them. A picture is shown small and opens in the image viewer, like
  a picture from a task. Any other file is a button that downloads it. A
  file that has been deleted from the server is named and marked as gone.

  `tone` is `primary` on a message of the user's own, whose bubble is in
  the primary colour, and `plain` elsewhere.
  """
  attr :id, :string, required: true
  attr :attachments, :list, required: true
  attr :tone, :string, default: "primary"

  def message_attachments(assigns) do
    ~H"""
    <ul id={@id} aria-label="Attached files" class="mb-1 mt-0.5 flex flex-wrap items-end gap-2">
      <li :for={attachment <- @attachments} id={"#{@id}-#{attachment.id}"} class="min-w-0 max-w-full">
        <%= cond do %>
          <% not attachment.present? -> %>
            <span
              data-attachment="gone"
              title="This file is no longer on the server."
              class={[file_class(@tone), "opacity-60"]}
            >
              <.icon name="hero-document-minus-mini" class="size-4 shrink-0" />
              <span class="truncate line-through">{attachment.name}</span>
              <span class="shrink-0">deleted</span>
            </span>
          <% attachment.image? -> %>
            <a
              href={attachment.url}
              data-attachment="image"
              aria-haspopup="dialog"
              aria-label={"Open #{attachment.name}"}
              title={attachment.name}
              class="file-image block cursor-zoom-in rounded-lg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-current"
            >
              <img
                src={attachment.url}
                alt={attachment.name}
                loading="lazy"
                class="block max-h-40 max-w-full rounded-xl bg-base-100 object-contain ring-1 ring-black/10"
              />
            </a>
          <% true -> %>
            <a
              href={attachment.url <> "?download=1"}
              download={attachment.name}
              data-attachment="file"
              title={"Download #{attachment.name}"}
              class={[file_class(@tone), "transition hover:brightness-110 active:scale-[0.98]"]}
            >
              <.icon name="hero-arrow-down-tray-mini" class="size-4 shrink-0" />
              <span class="truncate">{attachment.name}</span>
              <span class="shrink-0 tabular-nums opacity-70">
                {Attachments.size_label(attachment.size)}
              </span>
            </a>
        <% end %>
      </li>
    </ul>
    """
  end

  defp file_class(tone) do
    [
      "flex min-h-11 max-w-full items-center gap-1.5 rounded-lg px-2.5 text-xs font-medium",
      "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-current",
      if(tone == "primary",
        do: "bg-primary-content/15 ring-1 ring-primary-content/25",
        else: "bg-well ring-1 ring-rim"
      )
    ]
  end
end
