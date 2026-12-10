defmodule JosephWeb.ComposerComponents do
  @moduledoc """
  The message box, one for the dashboard's conversation with Joseph and
  the session page's box under the terminal, so the two look and behave
  the same: a glass well with the paperclip inside its outline, a box that
  grows with its text (the `Composer` hook), and a send button that is an
  icon alone.

  Its parts take their ids from `id`: the form is `<id>-form`, the well
  `<id>-box`, the box's wrapper `<id>-composer`, the box `<id>-body` and the
  send button `<id>-send`. The page puts the `attach_form/1` from
  `JosephWeb.AttachmentComponents` outside the form, with `box` set to
  `<id>-body`.
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]
  import JosephWeb.AttachmentComponents, only: [attach_button: 1, pending_attachments: 1]
  import JosephWeb.JosephComponents, only: [action: 1]

  @doc """
  The form with the message box. `upload` is the attachments' upload and
  `notice` what the server last said about sending them. The box's own
  attributes (`placeholder`, `aria-label`, `aria-describedby`, `data-keep`)
  go on the textarea.

  `inner_block` goes inside the well, after the paperclip: the dashboard's
  stash buttons. `after_box` goes between the well and the send button.
  """
  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :upload, :any, required: true
  attr :notice, :string, default: nil
  attr :attach_form, :string, default: "attach-form"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(placeholder data-keep)

  slot :inner_block
  slot :after_box

  def composer(assigns) do
    ~H"""
    <.form
      for={@form}
      id={"#{@id}-form"}
      phx-submit="send"
      data-has-attachments={@upload.entries != []}
      class={["relative flex flex-wrap items-end gap-2", @class]}
    >
      <.pending_attachments id="attachments-pending" upload={@upload} notice={@notice} />
      <%!-- The box is the browser's to keep: it holds a draft and its own
      height, which a change from the server must not undo. The paperclip
      (and on the dashboard the stash button) is inside the box's outline,
      so the text gets the form's width. --%>
      <div id={"#{@id}-box"} class="glass-field min-w-0 flex-1">
        <div id={"#{@id}-composer"} phx-update="ignore" class="flex min-w-0 flex-1">
          <textarea
            id={"#{@id}-body"}
            name={@form[:body].name}
            rows="1"
            phx-hook="Composer"
            data-max-lines="6"
            class="min-h-10 min-w-0 flex-1 resize-none overscroll-contain bg-transparent py-2 pl-3.5 pr-1 text-sm outline-none pointer-coarse:min-h-11 pointer-coarse:py-2.5"
            {@rest}
          ></textarea>
        </div>
        <.attach_button id="attach-files" for={@attach_form} inline />
        {render_slot(@inner_block)}
      </div>
      {render_slot(@after_box)}
      <.action
        id={"#{@id}-send"}
        variant="primary"
        type="submit"
        aria-label="Send"
        title="Send"
        class="glass-btn-icon glass-shine shrink-0"
      >
        <.icon name="hero-paper-airplane" class="size-4.5" />
      </.action>
    </.form>
    """
  end
end
