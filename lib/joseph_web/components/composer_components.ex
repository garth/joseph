defmodule JosephWeb.ComposerComponents do
  @moduledoc """
  The message box, one for the dashboard's conversation with Joseph and
  the session page's box under the terminal, so the two look and behave
  the same: a glass well with the paperclip inside its outline, a box that
  grows with its text (the `Composer` hook), and a send button that is an
  icon alone.

  On a narrow screen the send button is inside the outline too, and text
  that is more than one line beside the buttons goes above them, across the
  whole width (`.composer-box` in app.css, `place()` in the hook). The
  buttons stay where they were.

  Its parts take their ids from `id`: the form is `<id>-form`, the well
  `<id>-box`, the box's wrapper `<id>-composer`, the box `<id>-body` and the
  send button `<id>-send`. The page puts the `attach_form/1` from
  `JosephWeb.AttachmentComponents` outside the form, with `box` set to
  `<id>-body`.

  When dictation is set up (`Joseph.Dictation.enabled?/0`), a microphone
  button `<id>-mic` sits beside the paperclip, inside `<id>-dictation`,
  which the `Dictation` hook owns. Its words go into the box, and while the
  user speaks a row above the box (`<id>-dictation-live`) shows live text
  when the server has a live engine. On a session
  page `session` is the session's ID, so that the vocabulary puts its
  task's name first. On a touch screen the button is 44 pixels, and while
  it records a panel above the box (`<id>-dictation-panel`) says how to
  stop, with the time and the level, and is a stop button itself.

  The dashboard's box for Joseph's conversation sets `joseph`. The phone's
  assistant gesture then dictates into it, with a countdown above it
  (`<id>-assist`) before the words are sent, and while a reply is read
  aloud a "Stop reading" button shows above it (`#read-aloud`).
  """

  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]
  import JosephWeb.AttachmentComponents, only: [attach_button: 1, pending_attachments: 1]
  import JosephWeb.JosephComponents, only: [action: 1, progress_bar: 1]

  @doc """
  The form with the message box. `upload` is the attachments' upload and
  `notice` what the server last said about sending them. The box's own
  attributes (`placeholder`, `aria-label`, `aria-describedby`, `data-keep`)
  go on the textarea.

  `inner_block` goes inside the well, after the paperclip: the dashboard's
  stash buttons. `after_box` goes between the well and the send button.
  `above` goes first, across the whole width above the box: the
  dashboard's line that says which message a reply answers.
  """
  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :upload, :any, required: true
  attr :notice, :string, default: nil

  attr :unconfirmed, :list,
    default: [],
    doc: "the stored files of a message whose sending got no answer"

  attr :attach_form, :string, default: "attach-form"
  attr :class, :any, default: nil
  attr :dictation, :boolean, default: nil, doc: "defaults to `Joseph.Dictation.enabled?/0`"
  attr :session, :string, default: nil

  attr :joseph, :boolean,
    default: false,
    doc:
      "the box of Joseph's conversation, which the assistant gesture dictates into and by which replies are read aloud"

  attr :rest, :global, include: ~w(placeholder data-keep)

  slot :inner_block
  slot :after_box
  slot :above

  def composer(assigns) do
    assigns =
      if assigns.dictation == nil,
        do: assign(assigns, :dictation, Joseph.Dictation.enabled?()),
        else: assigns

    ~H"""
    <.form
      for={@form}
      id={"#{@id}-form"}
      phx-submit="send"
      data-has-attachments={@upload.entries != []}
      data-unconfirmed={@unconfirmed != []}
      class={["relative flex flex-wrap items-end gap-2", @class]}
    >
      {render_slot(@above)}
      <.read_aloud :if={@joseph} />
      <.pending_attachments
        id="attachments-pending"
        upload={@upload}
        unconfirmed={@unconfirmed}
        notice={@notice}
      />
      <%!-- The corrections of the last dictation, as chips that undo them.
      The Dictation hook fills it. --%>
      <div
        :if={@dictation}
        id={"#{@id}-corrections"}
        phx-update="ignore"
        hidden
        aria-label="Corrections to the dictated text"
        role="group"
        class="flex basis-full flex-wrap items-center gap-1.5 px-1"
      >
      </div>
      <%!-- What the live passes hear while the user speaks: a preview in
      faint ink, settled words then tentative ones, which the final text
      replaces. It is never in the box, so it cannot be sent. Screen
      readers are told the final text instead. --%>
      <div
        :if={@dictation}
        id={"#{@id}-dictation-live"}
        phx-update="ignore"
        hidden
        aria-hidden="true"
        class="dictation-live basis-full rounded-2xl border border-dashed border-rim px-3 py-1.5 text-sm leading-snug"
      >
        <span data-live-cut hidden class="text-ink-faint">… </span><span
          data-live-stable
          class="text-ink-muted"
        ></span><span data-live-tentative class="text-ink-faint italic"></span>
      </div>
      <%!-- The box is the browser's to keep: it holds a draft and its own
      height, which a change from the server must not undo. The paperclip
      (and on the dashboard the stash button) is inside the box's outline,
      so the text gets the form's width. On a narrow screen so is the send
      button, which the box reaches under. --%>
      <div id={"#{@id}-box"} class="composer-box glass-field min-w-0 flex-1">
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
          <%!-- The mark of a send that the phone's assistant gesture makes,
          with the app's proof that the phone is unlocked
          (assets/js/assist.js, Joseph.Phone.Unlock). The page fills it for
          that one send, so it is the browser's to keep too. --%>
          <input
            :if={@joseph}
            type="hidden"
            id={"#{@id}-assist-mark"}
            name={@form[:assist].name}
            value=""
            data-assist-mark
          />
          <%!-- What the app said of the lock as that send was made, for the
          server's log alone. --%>
          <input
            :if={@joseph}
            type="hidden"
            id={"#{@id}-assist-lock"}
            name={@form[:assist_lock].name}
            value=""
            data-assist-lock
          />
          <%!-- The message's key, which the Composer hook sets as it is sent. --%>
          <input type="hidden" id={"#{@id}-key"} name={@form[:key].name} data-message-key />
        </div>
        <.attach_button id="attach-files" for={@attach_form} inline />
        <.dictation_button :if={@dictation} id={@id} session={@session} assist={@joseph} />
        {render_slot(@inner_block)}
      </div>
      <p
        :if={@dictation}
        id={"#{@id}-dictation-message"}
        phx-update="ignore"
        role="alert"
        hidden
        class="glass glass-solid absolute right-2 bottom-full z-10 mb-2 max-w-80 rounded-2xl px-3 py-2 text-xs text-ink"
      >
      </p>
      <.dictation_panel :if={@dictation} id={@id} />
      {render_slot(@after_box)}
      <.action
        id={"#{@id}-send"}
        variant="primary"
        type="submit"
        aria-label="Send"
        title="Send"
        class="composer-send glass-btn-icon glass-shine shrink-0"
      >
        <.icon name="hero-paper-airplane" class="size-4.5" />
      </.action>
    </.form>
    """
  end

  @doc """
  The idempotency key for a message from the box, from the form's params.
  The `Composer` hook gives a message one key and sends it again with the
  same one while its text is unchanged, so `Joseph.Sessions.send_input/2`
  queues it once. What a reply answers (`reply_to`, a key of
  `JosephWeb.NeedsActions`) is part of the key, so the same words sent as
  another reply are another message. A key that is not the hook's is
  replaced with a new one.
  """
  def message_key(params, reply_to \\ nil) do
    key =
      case params["key"] do
        <<_::binary-size(32)>> = key -> if key =~ ~r/\A[0-9a-f]{32}\z/, do: key
        _other -> nil
      end

    "composed:#{key || Ecto.UUID.generate()}" <> if(reply_to, do: ":reply:#{reply_to}", else: "")
  end

  @doc """
  The microphone button inside the box's outline, the size of the
  paperclip. The `Dictation` hook owns it and its parts, so the server
  never draws them again: the button's state (`data-state`: `idle`,
  `starting`, `listening`, `transcribing`, `error`, on the button because
  LiveView keeps the `data-` attributes of an ignored element in step with
  the server), the level meter (`--level`), the time and the live region
  that says what is happening. `data-max-seconds` is the longest a
  dictation may be, which ends a recording that has no connection to the
  server to end it.
  """
  attr :id, :string, required: true
  attr :session, :string, default: nil
  attr :assist, :boolean, default: false, doc: "whether the assistant gesture dictates here"

  def dictation_button(assigns) do
    ~H"""
    <span
      id={"#{@id}-dictation"}
      phx-update="ignore"
      phx-hook="Dictation"
      data-box={"#{@id}-body"}
      data-message={"#{@id}-dictation-message"}
      data-corrections={"#{@id}-corrections"}
      data-panel={"#{@id}-dictation-panel"}
      data-live={"#{@id}-dictation-live"}
      data-session={@session}
      data-assist={@assist && "#{@id}-assist"}
      data-max-seconds={Joseph.Dictation.max_seconds()}
      class="dictation flex shrink-0 items-end"
    >
      <span data-dictation-time class="dictation-time self-center text-xs tabular-nums text-ink-muted"></span>
      <button
        type="button"
        id={"#{@id}-mic"}
        data-dictation-button
        data-state="idle"
        aria-label="Dictate"
        title="Dictate: tap, or hold to talk"
        class={[
          "dictation-button relative my-1 me-1 grid size-8 shrink-0 cursor-pointer place-items-center",
          "pointer-coarse:my-0 pointer-coarse:size-11 pointer-coarse:max-sm:me-0",
          "rounded-full text-ink-muted transition hover:bg-fill hover:text-ink active:scale-[0.95]",
          "focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-primary"
        ]}
      >
        <.icon name="hero-microphone" class="dictation-idle size-5 pointer-coarse:size-6" />
        <.icon name="hero-stop-solid" class="dictation-listening size-4" />
        <.icon name="hero-arrow-path" class="dictation-busy size-4.5 motion-safe:animate-spin" />
      </button>
      <span data-dictation-status role="status" class="sr-only"></span>
    </span>
    """
  end

  @doc """
  The panel over the box while a dictation records on a touch screen,
  which the `Dictation` hook shows and fills: what to do to stop ("Tap to
  stop", or "Release to stop" while the button is held), a tip about
  holding until the user has held it once, a level meter and the time. The
  whole panel is a stop button while that is what a tap would do. It is
  hidden on a screen with a mouse, where the button beside the box does
  the same.
  """
  attr :id, :string, required: true

  def dictation_panel(assigns) do
    ~H"""
    <div
      id={"#{@id}-dictation-panel"}
      phx-update="ignore"
      hidden
      class="dictation-panel absolute inset-x-0 bottom-full z-10 mb-2"
    >
      <button
        type="button"
        data-dictation-panel-stop
        aria-label="Stop dictating"
        class={[
          "glass flex min-h-16 w-full items-center gap-3 rounded-3xl py-2.5 pr-4 pl-2.5 text-left",
          "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
        ]}
      >
        <span class="dictation-panel-icon grid size-11 shrink-0 place-items-center rounded-full">
          <.icon name="hero-stop-solid" class="dictation-panel-stop size-5" />
          <.icon
            name="hero-arrow-path"
            class="dictation-panel-busy size-5 motion-safe:animate-spin"
          />
        </span>
        <span class="flex min-w-0 flex-1 flex-col gap-0.5">
          <span data-dictation-hint class="text-sm font-semibold text-ink"></span>
          <span data-dictation-tip class="text-xs text-ink-muted empty:hidden"></span>
        </span>
        <span class="dictation-meter" aria-hidden="true">
          <i></i><i></i><i></i><i></i><i></i>
        </span>
        <span
          data-dictation-panel-time
          class="min-w-9 text-right text-sm tabular-nums text-ink-muted empty:hidden"
        ></span>
      </button>
    </div>
    """
  end

  @doc """
  The countdown before the words of the phone's assistant gesture are sent
  (`assets/js/assist.js`): the words, all of them, a button that stops it
  and leaves the words in the box, one that sends at once, and the bar of a
  file's upload (`progress_bar/1`), which fills as the time goes: the words
  are sent when it is full. Long words scroll. A touch on the box, or a
  key, stops it too.

  It is a part of the conversation's lower stack that floats over the end
  of the list, as the "Working" line does (`assets/js/underlay.js`), so
  the list makes room for it and it is in view wherever the list is
  scrolled to. The `Dictation` hook shows it, so its `data-shown` is the
  browser's to keep. It does not blur what is behind it: its words have to
  be read in three seconds, and WebKit pays for each blur.
  """
  attr :id, :string, required: true

  def assist_countdown(assigns) do
    ~H"""
    <div
      id={"#{@id}-assist"}
      phx-update="ignore"
      data-underlay-float="wide"
      data-shown="false"
      inert
      role="group"
      aria-labelledby={"#{@id}-assist-title"}
      class="under-float glass glass-solid inset-x-0 origin-bottom py-2 pr-2 pl-4"
    >
      <p
        id={"#{@id}-assist-words"}
        data-assist-words
        class={[
          "max-h-[40dvh] overflow-y-auto pt-1 pr-2 pb-2 text-lg/7 wrap-anywhere",
          "whitespace-pre-wrap text-ink empty:hidden"
        ]}
      >
      </p>
      <div class="flex items-center gap-2">
        <p id={"#{@id}-assist-title"} class="min-w-0 flex-1 text-sm font-semibold text-ink">
          Sending to Joseph
        </p>
        <.action
          id={"#{@id}-assist-cancel"}
          type="button"
          class="min-h-11 shrink-0 bg-ink/10 hover:bg-ink/15"
          data-assist-cancel
        >
          Don't send
        </.action>
        <.action
          id={"#{@id}-assist-send"}
          type="button"
          variant="primary"
          class="min-h-11 shrink-0"
          data-assist-send
        >
          Send now
        </.action>
      </div>
      <div class="pt-2 pr-2 pb-1">
        <.progress_bar data-assist-bar />
      </div>
    </div>
    """
  end

  @doc """
  The "Stop reading" button over the conversation's box, shown while a
  reply is read aloud (`assets/js/read_aloud.js`, whose `ReadAloud` hook
  watches `#messages` from here), and the notice that a reply could not
  be read.
  """
  def read_aloud(assigns) do
    ~H"""
    <div
      id="read-aloud"
      phx-hook="ReadAloud"
      phx-update="ignore"
      data-messages="messages"
      hidden
      class="flex basis-full flex-wrap justify-center gap-2"
    >
      <p
        id="read-aloud-notice"
        data-read-aloud-notice
        role="status"
        class="text-center text-xs text-ink-muted empty:hidden"
      >
      </p>
      <button
        type="button"
        id="read-aloud-stop"
        data-read-aloud-stop
        class={[
          "glass-btn min-h-10 cursor-pointer gap-1.5 text-xs",
          "pointer-coarse:min-h-11"
        ]}
      >
        <.icon name="hero-speaker-x-mark" class="size-4" /> Stop reading
      </button>
    </div>
    """
  end
end
