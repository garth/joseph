defmodule JosephWeb.SettingsComponent do
  @moduledoc """
  The settings button in the header and the overlay it opens: the user's
  preferences, the harness, model and effort of Joseph and of tasks, how
  much the user hears of tasks' progress and how many days an archived
  task's files are kept (`Joseph.Preferences`), whether Joseph has a
  memory, the optional password, notifications on this device, and the
  browsers that are logged in.

  A browser that logged in with a link from `joseph login` may set, change
  or remove the password freely, because that link already shows access to
  the machine. A browser that logged in with the password has to give the
  password again to change or remove it.

  The button and the overlay are `JosephWeb.OverlayComponents.overlay/1`,
  the same as the history, memory, schedules and workspaces overlays':
  closed by the button, Esc, a click outside it or its close button, with
  the focus moved to its title and back. Below the `sm` width the phone's
  menu has a Settings item that opens it. Everything is read afresh each
  time it opens. What an action did is said in `#settings-status`, in the
  fixed header, since a component's flash does not reach the page.

  `on_mount/4`, in the `:device` live_session, hands it the device the
  page belongs to and opens it when the address has `settings=1`, which
  is where the old page's address, `/settings`, leads
  (`JosephWeb.RetiredPageController`). The sections are `content/1`; a new
  one goes there.
  """

  use JosephWeb, :live_component

  import JosephWeb.OverlayComponents, only: [overlay: 1, root_attrs: 2, say: 3]

  alias Joseph.Auth
  alias Joseph.Harness
  alias Joseph.Phone
  alias Joseph.Preferences
  alias Joseph.Push
  alias Joseph.Sessions
  alias Joseph.Speech
  alias JosephWeb.OverlayFeed

  @id "settings-menu"

  # How the app says letting Joseph ask where the phone is stands.
  @location_states ["on", "off", "permission", "background", "notifications"]

  @doc "The component's id, for `send_update/2`."
  def id, do: @id

  @doc "`on_mount` for the pages of a logged-in device."
  def on_mount(:default, params, _session, socket) do
    if connected?(socket) do
      send_update(__MODULE__,
        id: @id,
        current_device: socket.assigns[:current_device],
        open: params["settings"] in ["1", "open", "true"]
      )
    end

    # A component hears no broadcast itself, so the page passes on what
    # the Android apps' connections say (`Joseph.Phone`).
    {:cont,
     OverlayFeed.attach(socket, :settings_phone,
       topic: Phone.topic(),
       component: __MODULE__,
       id: @id,
       match: fn
         {:phone_changed, _device_id} -> {:ok, :phone}
         _other -> :skip
       end
     )}
  end

  @doc """
  The address that opens the overlay over the dashboard, keeping the
  other parameters of the old page's address.
  """
  def path(params) do
    ~p"/?#{params |> Map.delete("settings") |> Map.put("settings", "1")}"
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open: false,
       current_device: nil,
       status: nil,
       push_state: nil,
       phone_app: nil,
       phone_device: nil,
       phone_allowed: nil,
       phone_location: nil,
       phone_location_other: nil,
       phone_view: nil,
       app_push: nil,
       phone: nil,
       phones: %{},
       dictation: false,
       form: password_form()
     )}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:open, :changed]))

    socket =
      if assigns[:open] == true and not socket.assigns.open,
        do: open(socket),
        else: socket

    # An app connected or disconnected, or was enrolled or forgotten
    # (`on_mount/4` passes the broadcast on).
    socket =
      if :phone in (assigns[:changed] || []) and socket.assigns.open,
        do: load_phones(socket),
        else: socket

    # Another device logged in (`JosephWeb.Auth` passes it on).
    socket =
      if :devices in (assigns[:changed] || []) and socket.assigns.open,
        do: assign(socket, :devices, Auth.list_devices()),
        else: socket

    {:ok, socket}
  end

  # As with the other overlays, the button sends "open" or "close" for the
  # state it was drawn in, never a toggle.
  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open(socket)}
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event(event, params, socket) do
    if socket.assigns.open,
      do: settings_event(event, params, socket),
      else: {:noreply, socket}
  end

  # Nothing can be shown before the page has said whose device it is.
  defp open(%{assigns: %{current_device: nil}} = socket), do: socket

  defp open(socket) do
    socket
    |> assign(open: true, status: nil, push_state: nil, form: password_form())
    |> assign(
      phone_app: nil,
      phone_device: nil,
      phone_allowed: nil,
      phone_location: nil,
      phone_location_other: nil,
      phone_view: nil,
      app_push: nil
    )
    |> load()
    |> load_agents()
    |> assign_progress()
    |> assign_voice()
    |> assign_archive()
    |> assign(:memory_on, Joseph.Memory.enabled?())
  end

  defp close(socket), do: assign(socket, open: false, status: nil)

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents" {root_attrs(@open, @myself)}>
      <.overlay
        name="settings"
        open={@open}
        target={@myself}
        title="Settings"
        icon="hero-cog-6-tooth"
        close_label="Close settings"
        panel_class="settings-panel"
        status={@status}
      >
        <:summary>Agents, tasks, memory, the password and this device</:summary>
        <%!-- The sections, one after another (.settings-panel in app.css
        spaces them). Their events go to this component (phx-target). --%>
        <section id="agents" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">{agents_title(@agents)}</h2>
          <p class="mt-1 text-sm text-ink-muted">
            {agents_intro(@agents)} What you choose here comes before the defaults in AGENTS.md.
            It does not override a request or a rule: a task you ask Joseph to run on a
            particular model or effort still gets what you asked for, and so does one that a
            rule written in AGENTS.md names a model or effort for.
          </p>
          <p :if={@agents_error} id="agents-error" class="mt-3 text-sm text-error">
            {@agents_error}
          </p>
          <div class="mt-4 divide-y divide-rim">
            <.agent_group :for={group <- @agents} group={group} target={@myself} />
          </div>
        </section>

        <section id="progress" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">Progress of tasks</h2>
          <p class="mt-1 text-sm text-ink-muted">
            How much Joseph tells you about tasks while they work. A task's latest progress note
            is always on its card and page. Joseph can be asked to treat one task differently
            when it starts it.
          </p>
          <.form
            for={@progress_form}
            id="progress-form"
            phx-submit="progress_save"
            phx-target={@myself}
            class="mt-4 space-y-3"
          >
            <fieldset class="space-y-2">
              <legend class="sr-only">How much you hear</legend>
              <label
                :for={{value, title, text} <- progress_choices()}
                id={"progress-#{value}"}
                class="flex cursor-pointer items-start gap-3 rounded-xl bg-well p-3 ring-1 ring-rim transition hover:bg-fill has-[:checked]:bg-fill-hover has-[:checked]:ring-2 has-[:checked]:ring-primary"
              >
                <input
                  type="radio"
                  name={@progress_form[:level].name}
                  value={value}
                  checked={@progress_form[:level].value == value}
                  class="mt-0.5 accent-[var(--color-primary)]"
                />
                <span class="min-w-0">
                  <span class="block text-sm font-semibold">{title}</span>
                  <span class="block text-xs text-ink-muted">{text}</span>
                </span>
              </label>
            </fieldset>
            <div class="flex flex-wrap gap-2">
              <.action id="progress-save" variant="primary" type="submit">Save</.action>
            </div>
          </.form>
        </section>

        <section id="archive" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">Archived tasks</h2>
          <p class="mt-1 text-sm text-ink-muted">
            How many days an archived task's workspace is kept: its scratch area or worktree.
            Unarchive the task within that time and it is back as it was. After it the files are
            removed, within the hour. When the disk that holds them runs short of space, the
            oldest archived tasks' files are removed sooner. 0 removes them when the task is
            archived. A named workspace is never removed, and the files a task put out are kept
            either way.
          </p>
          <.form
            for={@archive_form}
            id="archive-form"
            phx-submit="archive_save"
            phx-target={@myself}
            class="mt-4 flex flex-wrap items-end gap-3"
          >
            <.input
              field={@archive_form[:days]}
              id="archive-days"
              type="number"
              label="Days to keep"
              min="0"
              max={Preferences.max_archive_days()}
              step="1"
              inputmode="numeric"
              required
            />
            <.action id="archive-save" variant="primary" type="submit">Save</.action>
          </.form>
          <p class="mt-5 text-sm text-ink-muted">
            A task that completed or was cancelled is archived by itself once it has been
            finished for the days below, a few tasks each hour. Archiving starts the days above
            for its worktree, which is then removed; its branch stays. A task is left in the
            list if it failed, needs a look, has work that is not committed or not pushed, has
            a pull request that is open or cannot be checked, or has a scratch area that is
            still there. 0 archives nothing by itself.
          </p>
          <.form
            for={@archive_after_form}
            id="archive-after-form"
            phx-submit="archive_after_save"
            phx-target={@myself}
            class="mt-4 flex flex-wrap items-end gap-3"
          >
            <.input
              field={@archive_after_form[:days]}
              id="archive-after-days"
              type="number"
              label="Days before archiving"
              min="0"
              max={Preferences.max_archive_days()}
              step="1"
              inputmode="numeric"
              required
            />
            <.action id="archive-after-save" variant="primary" type="submit">Save</.action>
          </.form>
        </section>

        <section id="memory" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">Memory</h2>
          <p class="mt-1 text-sm text-ink-muted">
            Joseph keeps what it learns about you and your repositories as files in the vault,
            and tasks on a repository see what it knows about that repository.
            <button
              type="button"
              id="memory-page"
              phx-click={
                JS.push("close", target: @myself)
                |> JS.push("open", target: "#" <> JosephWeb.MemoryComponent.id())
              }
              class="text-primary underline"
            >
              The Memory overlay
            </button>
            shows what it has kept. Turning memory off hides it from Joseph and from tasks and
            keeps the files. It applies to tasks at once, and to Joseph from its next start.
          </p>
          <div class="mt-4 flex flex-wrap items-center gap-3">
            <span id="memory-state" class="text-sm font-semibold">
              {if @memory_on, do: "Memory is on.", else: "Memory is off."}
            </span>
            <.action
              id="memory-toggle"
              variant={if @memory_on, do: "quiet", else: "primary"}
              phx-click="memory_toggle"
              phx-target={@myself}
            >
              {if @memory_on, do: "Turn off", else: "Turn on"}
            </.action>
          </div>
        </section>

        <section id="password" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">Password</h2>
          <p class="mt-1 text-sm text-ink-muted">
            <span :if={@password?} id="password-state">
              A password is set. You can log in with it from any browser.
            </span>
            <span :if={!@password?} id="password-state">
              No password is set. The only way to log in is a link from <code class="rounded-md bg-well px-1.5 py-0.5 text-xs text-ink">joseph login</code>,
              run on the machine Joseph runs on. Set a password to log in when you cannot reach that terminal.
            </span>
          </p>

          <.form
            for={@form}
            id="password-form"
            phx-submit="set_password"
            phx-target={@myself}
            class="mt-4 space-y-3"
          >
            <div :if={@needs_current?}>
              <label for="password-current" class="block text-sm font-medium">Current password</label>
              <input
                id="password-current"
                name={@form[:current].name}
                type="password"
                autocomplete="current-password"
                class={field_class()}
              />
            </div>
            <div>
              <label for="password-new" class="block text-sm font-medium">
                {if @password?, do: "New password", else: "Password"}
              </label>
              <input
                id="password-new"
                name={@form[:password].name}
                type="password"
                autocomplete="new-password"
                class={field_class()}
              />
              <p class="mt-1 text-xs text-ink-muted">At least 10 characters.</p>
            </div>
            <div>
              <label for="password-confirmation" class="block text-sm font-medium">
                The same again
              </label>
              <input
                id="password-confirmation"
                name={@form[:confirmation].name}
                type="password"
                autocomplete="new-password"
                class={field_class()}
              />
            </div>
            <p :if={@password_error} id="password-error" class="text-sm text-error">
              {@password_error}
            </p>
            <div class="flex gap-2">
              <.action id="password-save" variant="primary" type="submit">
                {if @password?, do: "Change password", else: "Set password"}
              </.action>
              <.action
                :if={@password?}
                id="password-remove"
                variant="danger"
                type="submit"
                name="remove"
                value="true"
                data-confirm="Remove the password?"
                data-confirm-detail="Logging in will need a link from the terminal again."
                data-confirm-action="Remove password"
                data-confirm-tone="danger"
              >
                Remove password
              </.action>
            </div>
          </.form>
        </section>

        <section
          id="notifications"
          phx-hook="Notifications"
          phx-target={@myself}
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Notifications on this device</h2>
          <p id="push-state" class="mt-1 text-sm text-ink-muted">
            {if @app_push, do: app_push_text(@app_push), else: push_text(@push_state)}
          </p>
          <div class="mt-3 flex gap-2">
            <.action
              :if={@app_push in [:off, :blocked]}
              id="app-push-enable"
              variant="primary"
              phx-click="app_push_on"
              phx-target={@myself}
            >
              <.icon name="hero-bell" class="size-4" />
              {if @app_push == :blocked, do: "Ask Android again", else: "Turn on notifications"}
            </.action>
            <.action
              :if={@app_push == :on}
              id="app-push-test"
              phx-click="push_test"
              phx-target={@myself}
            >
              Send a test
            </.action>
            <.action
              :if={@app_push in [:on, :blocked]}
              id="app-push-disable"
              variant="danger"
              phx-click="app_push_off"
              phx-target={@myself}
            >
              Turn off
            </.action>
            <.action
              :if={@push_state in ["off", "failed", "refused"]}
              id="push-enable"
              variant="primary"
              phx-click="push_enable"
              phx-target={@myself}
            >
              <.icon name="hero-bell" class="size-4" /> Turn on notifications
            </.action>
            <.action
              :if={@push_state == "on"}
              id="push-test"
              phx-click="push_test"
              phx-target={@myself}
            >
              Send a test
            </.action>
            <.action
              :if={@push_state == "on"}
              id="push-disable"
              variant="danger"
              phx-click="push_disable"
              phx-target={@myself}
            >
              Turn off
            </.action>
          </div>
        </section>

        <%!-- Drawn in the Android app alone: the Phone hook says what the
             app answered, and a browser, or an app from before it had a
             connection of its own, says nothing. --%>
        <section
          id="phone"
          phx-hook="Phone"
          phx-target={@myself}
          class={["glass-solid settings-card p-5", is_nil(@phone_app) && "hidden"]}
        >
          <h2 class="text-sm font-bold">This phone</h2>
          <p id="phone-state" class="mt-1 text-sm text-ink-muted">
            {phone_text(@phone_view, @phone)}
            <.clock
              :if={phone_time(@phone_view, @phone)}
              id="phone-time"
              at={phone_time(@phone_view, @phone)}
            />
          </p>
          <p
            :if={@phone_view in [:connected, :waiting] && @phone && @phone.adb}
            id="phone-adb"
            class="mt-1 text-sm text-ink-muted"
          >
            {adb_text(@phone.adb)}
            <.clock id="phone-adb-time" at={@phone.adb.at} />
          </p>
          <p
            :if={@phone_view in [:connected, :waiting] && @phone && lock_text(@phone)}
            id="phone-lock"
            class="mt-1 text-sm text-ink-muted"
          >
            {lock_text(@phone)}
          </p>
          <div
            :if={@phone_view in [:connected, :waiting] && @phone_location}
            id="phone-location"
            class="mt-4 border-t border-rim pt-3"
          >
            <h3 class="text-sm font-medium">Where this phone is</h3>
            <p
              :if={@phone_location_other}
              id="phone-location-other"
              class="mt-1 text-sm text-ink-muted"
            >
              Joseph asks one phone only, the one that was connected first, and that is {@phone_location_other}. To have it ask this one, disconnect that one first.
            </p>
            <p
              :if={!@phone_location_other || @phone_location != "off"}
              id="phone-location-state"
              class="mt-1 text-sm text-ink-muted"
            >
              {location_text(@phone_location)}
            </p>
            <div class="mt-3 flex gap-2">
              <.action
                :if={@phone_location == "off" && !@phone_location_other}
                id="phone-location-on"
                phx-click="phone_location_on"
                phx-target={@myself}
              >
                <.icon name="hero-map-pin" class="size-4" /> Let Joseph ask
              </.action>
              <.action
                :if={@phone_location != "off"}
                id="phone-location-off"
                variant="danger"
                phx-click="phone_location_off"
                phx-target={@myself}
              >
                Stop letting Joseph ask
              </.action>
            </div>
          </div>
          <div class="mt-3 flex gap-2">
            <.action
              :if={
                @phone_view in [
                  :off,
                  :stale,
                  :failed
                ]
              }
              id="phone-connect"
              variant="primary"
              phx-click="phone_connect"
              phx-target={@myself}
            >
              <.icon name="hero-link" class="size-4" /> Connect this phone
            </.action>
            <.action
              :if={
                @phone_view in [
                  :connected,
                  :waiting
                ]
              }
              id="phone-disconnect"
              variant="danger"
              phx-click="phone_disconnect"
              phx-target={@myself}
            >
              Disconnect
            </.action>
          </div>
        </section>

        <%!-- The choice is kept in this browser, so the KeepScreenOnSetting
             hook (assets/js/wake_lock.js) ticks the box and says where
             things stand, and the server never draws its inside again. --%>
        <section
          id="screen"
          phx-hook="KeepScreenOnSetting"
          phx-update="ignore"
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Screen on this device</h2>
          <label class="mt-3 flex cursor-pointer items-start gap-3 rounded-xl bg-well p-3 ring-1 ring-rim transition hover:bg-fill has-[:checked]:bg-fill-hover has-[:checked]:ring-2 has-[:checked]:ring-primary has-[:disabled]:cursor-default">
            <input
              type="checkbox"
              id="keep-screen-on"
              data-keep-on
              aria-describedby="keep-screen-on-state"
              class="mt-0.5 size-4 shrink-0 accent-[var(--color-primary)]"
            />
            <span class="text-sm font-semibold">Keep the screen on while Joseph is open</span>
          </label>
          <p
            id="keep-screen-on-state"
            data-keep-on-state
            role="status"
            class="mt-2 text-sm text-ink-muted"
          >
          </p>
          <p
            id="keep-screen-on-note"
            data-keep-on-note
            class="mt-1 text-sm text-ink-muted"
          >
            {if @dictation,
              do:
                "Either way, the screen stays on while you dictate and while a reply is read aloud.",
              else: "Either way, the screen stays on while a reply is read aloud."}
          </p>
        </section>

        <%!-- The key is kept in this browser, so the PushToTalkSetting hook
             (assets/js/ptt.js) fills the list and keeps the choice, and the
             server never draws its inside again. --%>
        <section
          :if={@dictation}
          id="push-to-talk"
          phx-hook="PushToTalkSetting"
          phx-update="ignore"
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Push-to-talk on this device</h2>
          <p class="mt-1 text-sm text-ink-muted">
            Hold a key to dictate into the message box, and let go to stop. The words go into the box
            and are not sent until you send them. A foot pedal or a Bluetooth button that acts as a
            keyboard can be set to send the key.
          </p>
          <div class="mt-3 flex flex-wrap items-end gap-3">
            <div>
              <label for="push-to-talk-key" class="block text-sm font-medium">Key</label>
              <select id="push-to-talk-key" data-ptt-key class={field_class()}></select>
            </div>
            <.action id="push-to-talk-other" type="button" data-ptt-other>
              Use another key
            </.action>
          </div>
          <p id="push-to-talk-state" data-ptt-state role="status" class="mt-2 text-sm text-ink-muted">
          </p>
        </section>

        <%!-- Kept in this browser too, by the ReadAloudSetting hook
             (assets/js/read_aloud.js), which says which voice reads.
             LiveView goes on updating data-voice, though it ignores what
             is inside. --%>
        <section
          id="settings-read-aloud"
          phx-hook="ReadAloudSetting"
          phx-update="ignore"
          data-voice={@voice && Speech.label(@voice)}
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Read replies aloud on this device</h2>
          <p class="mt-1 text-sm text-ink-muted">
            Joseph's new replies are read aloud while the conversation is open. Code blocks and web addresses are left out. Stop reading with the button above the message box, or with Escape.
          </p>
          <label class="mt-3 flex items-center gap-2 text-sm font-medium">
            <input
              type="checkbox"
              id="settings-read-aloud-on"
              data-read-aloud-on
              class="checkbox checkbox-sm"
            /> Read replies aloud
          </label>
          <label class="mt-3 flex items-start gap-2 text-sm font-medium">
            <input
              type="checkbox"
              id="settings-read-aloud-device"
              data-read-aloud-device
              class="checkbox checkbox-sm mt-0.5"
            />
            <span>
              Use this device's own voice when the server's cannot be used
              <span class="block font-normal text-ink-muted">
                The device's voice may send the words to the company that makes it, such as Google.
              </span>
            </span>
          </label>
          <div class="mt-3 flex flex-wrap items-center gap-3">
            <.action id="settings-read-aloud-try" type="button" data-read-aloud-try>
              <.icon name="hero-speaker-wave" class="size-4" /> Hear the voice
            </.action>
          </div>
          <p
            id="settings-read-aloud-state"
            data-read-aloud-state
            role="status"
            class="mt-2 text-sm text-ink-muted"
          >
          </p>
        </section>

        <section
          :if={length(@voices) > 1}
          id="settings-voice"
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Joseph's voice</h2>
          <p class="mt-1 text-sm text-ink-muted">
            The voice that reads replies aloud, on every device.
          </p>
          <.form
            for={@voice_form}
            id="settings-voice-form"
            phx-change="voice_save"
            phx-submit="voice_save"
            phx-target={@myself}
            class="mt-3"
          >
            <label for="settings-voice-name" class="block text-sm font-medium">Voice</label>
            <select id="settings-voice-name" name={@voice_form[:name].name} class={field_class()}>
              {Phoenix.HTML.Form.options_for_select(@voices, @voice_form[:name].value)}
            </select>
          </.form>
        </section>

        <%!-- Drawn in the Android app alone, from 0.4.1: the
             AssistantSetting hook (assets/js/assist.js) asks the app
             whether it is the phone's digital assistant and shows the
             section. It needs dictation. --%>
        <section
          :if={@dictation}
          id="settings-assistant"
          phx-hook="AssistantSetting"
          phx-update="ignore"
          hidden
          class="glass-solid settings-card p-5"
        >
          <h2 class="text-sm font-bold">Joseph as this phone's assistant</h2>
          <p class="mt-1 text-sm text-ink-muted">
            Make Joseph the phone's digital assistant, and holding the power button opens the conversation with the microphone on, over the lock screen too. Pause when you have finished, or tap, and what you said is sent. Over the lock screen, the phone asks you to unlock it first.
          </p>
          <p
            id="settings-assistant-state"
            data-assistant-state
            role="status"
            class="mt-2 text-sm text-ink-muted"
          >
          </p>
          <div class="mt-3 flex gap-2">
            <.action id="settings-assistant-open" type="button" data-assistant-open>
              <.icon name="hero-cog-6-tooth" class="size-4" /> Open Android's settings
            </.action>
          </div>
        </section>

        <section id="devices" class="glass-solid settings-card p-5">
          <h2 class="text-sm font-bold">Logged-in browsers</h2>
          <p id="devices-hint" class="mt-1 text-xs text-ink-muted">
            A browser or app that is not used for {Auth.unused_days()} days is logged out.
          </p>
          <ul class="mt-3 divide-y divide-rim">
            <li
              :for={device <- @devices}
              id={"device-#{device.id}"}
              class="flex items-center gap-3 py-2.5 text-sm"
            >
              <.icon name="hero-computer-desktop" class="size-5 text-ink-faint" />
              <div class="min-w-0">
                <p class="truncate font-medium">
                  {device.name}
                  <span
                    :if={device.id == @current_device.id}
                    data-tone="accent"
                    class="glass-chip ml-1"
                  >
                    this browser
                  </span>
                </p>
                <%!-- The time and ID are those a login's notice gives
                     (`Joseph.Auth.login_line/1`), to find it by. --%>
                <p class="text-xs text-ink-muted">
                  Logged in {Auth.how(device)} at
                  <span id={"device-#{device.id}-login"}>{Auth.login_time(device)}</span>
                  · <span id={"device-#{device.id}-id"}>ID {Auth.short_id(device)}</span>
                  · last used
                  <.clock
                    id={"device-#{device.id}-seen"}
                    at={device.last_seen_at || device.inserted_at}
                  />
                  <span :if={@phones[device.id]} id={"device-#{device.id}-app"}>
                    · {if @phones[device.id].connected,
                      do: "app connected",
                      else: "app not connected"}
                  </span>
                  <%!-- Which device adb's address comes from, since only
                       one device's app is believed for a phone. --%>
                  <span
                    :if={@phones[device.id] && @phones[device.id].adb && @phones[device.id].adb.port}
                    id={"device-#{device.id}-adb"}
                  >
                    · says where adb is on {@phones[device.id].adb.node}
                  </span>
                </p>
              </div>
              <.action
                :if={device.id != @current_device.id}
                id={"revoke-#{device.id}"}
                variant="danger"
                class="ml-auto"
                phx-click="revoke"
                phx-target={@myself}
                phx-value-id={device.id}
                data-confirm={"Log out #{device.name}?"}
                data-confirm-detail="That device will have to log in again."
                data-confirm-action="Log out"
                data-confirm-tone="danger"
              >
                Log out
              </.action>
              <.link
                :if={device.id == @current_device.id}
                href={~p"/logout"}
                method="delete"
                id="logout"
                class="glass-btn ml-auto"
              >
                <.icon name="hero-arrow-right-start-on-rectangle-mini" class="size-4" /> Log out
              </.link>
            </li>
          </ul>
        </section>

        <section id="server-status-section" class="glass-solid settings-card p-5">
          <.link
            href={~p"/dashboard/live"}
            id="settings-server-status"
            class="group -m-2 flex items-center gap-3 rounded-xl p-2 transition hover:bg-fill focus-visible:outline-2 focus-visible:outline-primary"
          >
            <.icon name="hero-cpu-chip" class="size-5 shrink-0 text-ink-faint" />
            <span class="min-w-0">
              <span class="block text-sm font-bold">Server status</span>
              <span class="block text-sm text-ink-muted">
                CPU, memory and disks, the processes inside the server, the database and its metrics.
              </span>
            </span>
            <.icon
              name="hero-chevron-right-mini"
              class="ml-auto size-5 shrink-0 text-ink-faint transition group-hover:translate-x-0.5 motion-reduce:transition-none"
            />
          </.link>
        </section>
      </.overlay>
    </div>
    """
  end

  attr :group, :map, required: true
  attr :target, :any, required: true

  # The model and effort of one kind of agent. The choices are the ones
  # its harness declares.
  defp agent_group(assigns) do
    ~H"""
    <.form
      for={@group.form}
      id={"#{@group.id}-form"}
      phx-change="agent_change"
      phx-target={@target}
      phx-submit="agent_save"
      class="space-y-3 py-4 first:pt-0 last:pb-0"
    >
      <input type="hidden" name={@group.form[:scope].name} value={@group.id} />
      <div>
        <h3 class="text-sm font-medium">{@group.title}</h3>
        <p id={"#{@group.id}-note"} class="mt-1 text-sm text-ink-muted">{@group.note}</p>
      </div>
      <div :if={length(@group.harnesses) > 1}>
        <label for={"#{@group.id}-harness"} class="block text-sm font-medium">Harness</label>
        <select
          id={"#{@group.id}-harness"}
          name={@group.form[:harness].name}
          class={field_class()}
        >
          {Phoenix.HTML.Form.options_for_select(
            harness_choices(@group),
            @group.form[:harness].value
          )}
        </select>
      </div>
      <p
        :if={@group.models == [] and !@group.custom? and @group.efforts == []}
        id={"#{@group.id}-none"}
        class="text-sm text-ink-muted"
      >
        The {@group.harness} harness takes neither a model nor an effort level.
      </p>
      <div class="grid gap-3 sm:grid-cols-2">
        <div :if={@group.models != [] or @group.custom?}>
          <label for={"#{@group.id}-model"} class="block text-sm font-medium">Model</label>
          <select id={"#{@group.id}-model"} name={@group.form[:model].name} class={field_class()}>
            {Phoenix.HTML.Form.options_for_select(
              model_choices(@group),
              @group.form[:model].value
            )}
          </select>
          <input
            :if={@group.form[:model].value == other()}
            id={"#{@group.id}-model-name"}
            name={@group.form[:model_name].name}
            value={@group.form[:model_name].value}
            type="text"
            placeholder="The model's full name"
            aria-label="The model's full name"
            autocapitalize="none"
            autocorrect="off"
            autocomplete="off"
            spellcheck="false"
            class={field_class()}
          />
          <p
            :if={@group.form[:model].value == other() and @group.model_hint}
            id={"#{@group.id}-model-hint"}
            class="mt-1 text-xs text-ink-muted"
          >
            {Joseph.Harness.model_choices(%{models: @group.models, model_hint: @group.model_hint})}.
          </p>
        </div>
        <div :if={@group.efforts != []}>
          <label for={"#{@group.id}-effort"} class="block text-sm font-medium">Effort</label>
          <select id={"#{@group.id}-effort"} name={@group.form[:effort].name} class={field_class()}>
            {Phoenix.HTML.Form.options_for_select(
              [{default_label(@group.configured.effort), ""} | @group.efforts],
              @group.form[:effort].value
            )}
          </select>
        </div>
      </div>
      <p
        :for={what <- @group.ignored}
        id={"#{@group.id}-ignored-#{what}"}
        class="text-sm text-warning"
      >
        The {@group.harness} harness no longer takes the {what} saved here ({Map.get(
          @group.chosen,
          what
        )}), so the default applies until you choose another.
      </p>
      <p :if={@group.error} id={"#{@group.id}-error"} class="text-sm text-error">
        {@group.error}
      </p>
      <p id={"#{@group.id}-state"} class="text-xs text-ink-muted">{@group.state}</p>
      <div class="flex flex-wrap gap-2">
        <.action id={"#{@group.id}-save"} variant="primary" type="submit">Save</.action>
        <.action
          :if={@group.chosen.model || @group.chosen.effort || @group.chosen_harness}
          id={"#{@group.id}-clear"}
          type="submit"
          name="clear"
          value="true"
        >
          Back to the defaults
        </.action>
      </div>
    </.form>
    """
  end

  defp settings_event("agent_change", %{"agent" => params}, socket) do
    {:noreply, update_group(socket, params["scope"], &change(&1, params))}
  end

  defp settings_event("agent_save", %{"agent" => params} = all, socket) do
    clear? = all["clear"] == "true"

    case Enum.find(socket.assigns.agents, &(&1.id == params["scope"])) do
      nil ->
        {:noreply, socket}

      group ->
        attrs = %{
          harness: harness_param(group, params),
          model: model_param(params),
          effort: params["effort"]
        }

        result =
          cond do
            clear? -> Preferences.clear(group.scope, group.harness)
            attrs.model == :missing -> true
            true -> Preferences.put(group.scope, attrs)
          end

        socket =
          case result do
            {:ok, _chosen} ->
              socket |> say(:info, saved_text(group.scope)) |> load_agents()

            true ->
              message = "Give the model's full name, or choose one from the list."
              update_group(socket, group.id, &put_params(&1, params, message))

            {:error, {:unsupported, _, _, _, _} = refusal} ->
              message = refusal |> Harness.refusal() |> capitalise()
              update_group(socket, group.id, &put_params(&1, params, message))

            {:error, _reason} ->
              load_agents(socket)
          end

        {:noreply, socket}
    end
  end

  defp settings_event("progress_save", %{"progress" => %{"level" => level}}, socket) do
    socket =
      case Preferences.put_progress(level) do
        {:ok, _level} -> say(socket, :info, "Saved. It applies to tasks at once.")
        {:error, :invalid} -> socket
      end

    {:noreply, assign_progress(socket)}
  end

  defp settings_event("progress_save", _params, socket), do: {:noreply, socket}

  defp settings_event("voice_save", %{"voice" => %{"name" => name}}, socket) do
    socket =
      case Speech.choose(name) do
        {:ok, name} -> say(socket, :info, "Joseph now reads in the voice #{Speech.label(name)}.")
        {:error, :unknown} -> say(socket, :error, "That voice is not installed.")
      end

    {:noreply, assign_voice(socket)}
  end

  defp settings_event("voice_save", _params, socket), do: {:noreply, socket}

  defp settings_event("archive_save", %{"archive" => %{"days" => days}}, socket) do
    socket =
      case Preferences.put_archive_days(days) do
        {:ok, _days} ->
          socket
          |> say(:info, "Saved. It applies from the next sweep, within the hour.")
          |> assign_archive()

        {:error, :invalid} ->
          message = "Give a whole number of days from 0 to #{Preferences.max_archive_days()}."

          assign(
            socket,
            :archive_form,
            to_form(%{"days" => days}, as: :archive, errors: [days: {message, []}])
          )
      end

    {:noreply, socket}
  end

  defp settings_event("archive_save", _params, socket), do: {:noreply, socket}

  defp settings_event("archive_after_save", %{"archive_after" => %{"days" => days}}, socket) do
    socket =
      case Preferences.put_archive_after_days(days) do
        {:ok, _days} ->
          socket
          |> say(:info, "Saved. It applies from the next sweep, within the hour.")
          |> assign_archive()

        {:error, :invalid} ->
          message = "Give a whole number of days from 0 to #{Preferences.max_archive_days()}."

          assign(
            socket,
            :archive_after_form,
            to_form(%{"days" => days}, as: :archive_after, errors: [days: {message, []}])
          )
      end

    {:noreply, socket}
  end

  defp settings_event("archive_after_save", _params, socket), do: {:noreply, socket}

  defp settings_event("memory_toggle", _params, socket) do
    on? = not Joseph.Memory.enabled?()
    :ok = Joseph.Memory.put_enabled(on?)

    {:noreply,
     socket
     |> assign(:memory_on, on?)
     |> say(:info, if(on?, do: "Memory is on.", else: "Memory is off."))}
  end

  defp settings_event("set_password", %{"password" => params} = all, socket) do
    remove? = all["remove"] == "true"

    current =
      if socket.assigns.needs_current?,
        do: Auth.check_password(params["current"] || ""),
        else: :ok

    result =
      case current do
        {:error, :invalid} ->
          {:error, "The current password is not right."}

        {:error, reason} ->
          {:error, JosephWeb.Auth.held_off_message(reason, "passwords")}

        :ok ->
          cond do
            remove? ->
              Auth.remove_password()

            params["password"] != params["confirmation"] ->
              {:error, "The two passwords are not the same."}

            true ->
              Auth.set_password(params["password"] || "")
          end
      end

    socket =
      case result do
        :ok ->
          message =
            if remove?, do: "The password has been removed.", else: "The password has been set."

          socket |> say(:info, message) |> assign(:form, password_form()) |> load()

        {:error, {:too_short, length}} ->
          assign(socket, :password_error, "The password needs at least #{length} characters.")

        {:error, message} ->
          assign(socket, :password_error, message)
      end

    {:noreply, socket}
  end

  # The browser reports what it can do: "on", "off", or why not. A browser
  # that is on gives its subscription, and is on only if the server has it
  # for this device: one the server refuses would otherwise look on and
  # get nothing.
  defp settings_event("push_state", %{"state" => "on"} = report, socket) do
    device = socket.assigns.current_device

    held? =
      case report do
        %{"subscription" => subscription} -> Push.subscribe(device, subscription) == :ok
        # A page from before the update does not send it.
        _ -> Push.subscribed?(device)
      end

    {:noreply,
     socket |> assign(:push_state, if(held?, do: "on", else: "refused")) |> view_phone()}
  end

  defp settings_event("push_state", %{"state" => state}, socket) do
    device = socket.assigns.current_device
    # A browser that has lost its subscription is no use to send to.
    if Push.subscribed?(device), do: Push.unsubscribe(device)
    {:noreply, socket |> assign(:push_state, state) |> view_phone()}
  end

  defp settings_event("push_enable", _params, socket) do
    {:noreply, push_event(socket, "push:enable", %{key: Push.public_key()})}
  end

  defp settings_event("push_subscribed", subscription, socket) do
    case Push.subscribe(socket.assigns.current_device, subscription) do
      :ok -> {:noreply, assign(socket, :push_state, "on")}
      {:error, _} -> {:noreply, assign(socket, :push_state, "failed")}
    end
  end

  defp settings_event("push_disable", _params, socket) do
    {:noreply, push_event(socket, "push:disable", %{})}
  end

  defp settings_event("push_unsubscribed", _params, socket) do
    Push.unsubscribe(socket.assigns.current_device)
    {:noreply, assign(socket, :push_state, "off")}
  end

  defp settings_event("push_test", _params, socket) do
    notification = %{
      title: "Joseph",
      body: "Notifications work on this device.",
      url: "/?settings=1",
      tag: "test",
      category: "test"
    }

    socket =
      case Push.notify(notification, device: socket.assigns.current_device) do
        0 ->
          say(
            socket,
            :error,
            if(socket.assigns.push_state == "app",
              do: "Notifications are not on for this phone, so no test was sent.",
              else: "The push service did not accept the test. See the server log."
            )
          )

        _ ->
          say(socket, :info, "Sent. It should arrive in a moment.")
      end

    {:noreply, socket}
  end

  # What the Android app says of its own connection (the Phone hook):
  # whether it holds a key, and the device it enrolled the key for.
  defp settings_event("phone_state", %{"state" => state} = params, socket)
       when state in ["on", "off", "failed"] do
    device = if is_binary(params["device"]), do: params["device"]
    # Whether Android lets the app show notifications, when the app says.
    allowed = if is_boolean(params["notifications"]), do: params["notifications"]

    # Whether the user has let Joseph ask where the phone is, and what
    # Android makes of it. The switch is the phone's, so the app's word
    # is what is shown.
    location = if params["location"] in @location_states, do: params["location"]

    {:noreply,
     socket
     |> assign(:phone_app, state)
     |> assign(:phone_device, device)
     |> assign(:phone_allowed, allowed)
     |> assign(:phone_location, location)
     |> view_phone()}
  end

  defp settings_event("phone_state", _params, socket), do: {:noreply, socket}

  # The app asks the user itself before it lets Joseph ask where the
  # phone is, and says how it stands in its next `phone_state`.
  defp settings_event("phone_location_on", _params, socket) do
    {:noreply, push_event(socket, "phone:location", %{on: true})}
  end

  defp settings_event("phone_location_off", _params, socket) do
    {:noreply, push_event(socket, "phone:location", %{on: false})}
  end

  defp settings_event("phone_connect", _params, socket) do
    {:noreply, push_event(socket, "phone:connect", %{})}
  end

  # The app has made a key pair and hands over the public half. This page
  # is logged in as the device, so the key becomes that device's.
  defp settings_event("phone_enrol", %{"public_key" => public_key} = params, socket) do
    device = socket.assigns.current_device

    case Phone.enrol(device, public_key, params["app"]) do
      {:ok, key} ->
        # The app is told which key was taken, so that it starts with
        # that key and no other it may have made since. The device it is
        # for, the app learns from the server when it connects.
        {:noreply,
         socket
         |> assign(:phone_app, "on")
         |> assign(:phone_device, nil)
         |> load()
         |> view_phone()
         |> push_event("phone:enrolled", %{public_key: key.public_key})}

      {:error, _reason} ->
        {:noreply, socket |> assign(:phone_app, "failed") |> view_phone()}
    end
  end

  defp settings_event("phone_enrol", _params, socket),
    do: {:noreply, socket |> assign(:phone_app, "failed") |> view_phone()}

  # The app asks the user itself before it disconnects, and says when it
  # has (`phone_forget`): nothing is forgotten here on the button alone.
  defp settings_event("phone_disconnect", _params, socket) do
    {:noreply, push_event(socket, "phone:disconnect", %{})}
  end

  defp settings_event("phone_forget", _params, socket) do
    Phone.forget(socket.assigns.current_device)

    {:noreply,
     socket
     |> assign(:phone_app, "off")
     |> assign(:phone_device, nil)
     |> load()
     |> view_phone()}
  end

  # Notifications in the Android app, which come over its own connection
  # (`Joseph.Phone.Outbox`). The app is asked to see that Android lets it
  # show them, and says what Android answered in its next `phone_state`.
  defp settings_event("app_push_on", _params, socket) do
    Phone.set_notifications(socket.assigns.current_device, true)
    {:noreply, socket |> load_phones() |> push_event("phone:ask-notifications", %{})}
  end

  defp settings_event("app_push_off", _params, socket) do
    Phone.set_notifications(socket.assigns.current_device, false)
    {:noreply, load_phones(socket)}
  end

  defp settings_event("revoke", %{"id" => id}, socket) do
    device = socket.assigns.current_device
    if id != device.id, do: Auth.revoke_device(id, device)
    {:noreply, load(socket)}
  end

  defp load(socket) do
    password? = Auth.password_set?()

    socket
    |> assign(:password?, password?)
    |> assign(:password_error, nil)
    |> assign(:needs_current?, password? and socket.assigns.current_device.method == "password")
    |> assign(:devices, Auth.list_devices())
    |> assign(:dictation, Joseph.Dictation.enabled?())
    |> load_phones()
  end

  defp load_phones(socket) do
    phones = Phone.statuses()

    socket
    |> assign(:phones, phones)
    |> assign(:phone, phones[socket.assigns.current_device.id])
    |> view_phone()
  end

  # What the "This phone" section shows, worked out again whenever
  # something it depends on has changed.
  defp view_phone(socket) do
    assigns = socket.assigns

    view =
      phone_view(assigns.phone_app, assigns.phone_device, assigns.current_device, assigns.phone)

    socket
    |> assign(:phone_view, view)
    |> assign(:phone_location_other, location_other(view, assigns.current_device))
    |> assign(:app_push, app_push(assigns.push_state, view, assigns.phone, assigns.phone_allowed))
  end

  # The value of the entry in the list of models that stands for a name
  # typed in. No harness has a model called this.
  @other "~other"
  defp other, do: @other

  # The ids begin settings-, because the dashboard under the overlay has
  # ids that begin coordinator- and tasks-.
  @groups [
    {:coordinator, "settings-coordinator", "Joseph"},
    {:tasks, "settings-tasks", "Session agents"}
  ]

  defp load_agents(socket) do
    described =
      for {scope, id, title} <- @groups, do: {scope, id, title, Preferences.describe(scope)}

    agents =
      for {scope, id, title, {:ok, about}} <- described do
        group(
          %{
            scope: scope,
            id: id,
            title: title,
            note: note(scope),
            state: state(scope),
            about: about,
            harnesses: about.harnesses,
            configured_harness: about.configured_harness,
            chosen_harness: about.chosen_harness
          },
          about.harness
        )
      end

    error =
      Enum.find_value(described, fn
        {_scope, _id, _title, {:error, {:invalid_policy, problems}}} ->
          "AGENTS.md cannot be read as a policy, so nothing can be chosen here until it is " <>
            "put right: #{Enum.join(problems, "; ")}"

        {_scope, _id, _title, {:error, reason}} ->
          "The policy cannot be read: #{inspect(reason)}"

        _ ->
          nil
      end)

    socket |> assign(:agents, agents) |> assign(:agents_error, error)
  end

  # The group as it shows `harness`: its options and what was chosen for it.
  defp group(group, harness) do
    about = group.about.by_harness[harness] || group.about.by_harness[group.about.harness]
    models = about.options.models
    model = about.chosen.model

    params =
      cond do
        model == nil or :model in about.ignored -> %{"model" => "", "model_name" => ""}
        model in models -> %{"model" => model, "model_name" => ""}
        true -> %{"model" => @other, "model_name" => model}
      end

    effort = if :effort in about.ignored, do: "", else: about.chosen.effort || ""

    Map.merge(group, %{
      harness: harness,
      models: models,
      custom?: about.options[:model_pattern] != nil,
      model_hint: about.options[:model_hint],
      efforts: about.options.efforts,
      chosen: about.chosen,
      configured: about.configured,
      ignored: about.ignored,
      error: nil,
      form:
        agent_form(group.id, params |> Map.put("effort", effort) |> Map.put("harness", harness))
    })
  end

  # A change to the form. Another harness shows what was chosen for it.
  defp change(group, %{"harness" => harness})
       when is_binary(harness) and harness != group.harness do
    if harness in group.harnesses, do: group(group, harness), else: group
  end

  defp change(group, params), do: put_params(group, params, nil)

  # The harness the form saves: none when it is the one AGENTS.md names,
  # so that a change to AGENTS.md is followed.
  defp harness_param(group, params) do
    case params["harness"] do
      harness when harness in [nil, ""] -> group.chosen_harness
      harness -> if harness == group.configured_harness, do: nil, else: harness
    end
  end

  defp harness_choices(group) do
    for name <- group.harnesses do
      if name == group.configured_harness,
        do: {"#{name} (from AGENTS.md)", name},
        else: {name, name}
    end
  end

  defp agents_title(agents) do
    if Enum.any?(agents, &(length(&1.harnesses) > 1)),
      do: "Harness, model and effort",
      else: "Model and effort"
  end

  defp agents_intro(agents) do
    if Enum.any?(agents, &(length(&1.harnesses) > 1)),
      do:
        "Which harness the agents run in, which model they run on and how hard they think. " <>
          "Each harness keeps its own model and effort.",
      else: "Which model the agents run on and how hard they think."
  end

  defp agent_form(id, params) do
    to_form(Map.put(params, "scope", id), as: :agent, id: id)
  end

  defp update_group(socket, id, fun) do
    agents = Enum.map(socket.assigns.agents, &if(&1.id == id, do: fun.(&1), else: &1))
    assign(socket, :agents, agents)
  end

  defp put_params(group, params, error) do
    params = params |> Map.take(~w(model model_name effort)) |> Map.put("harness", group.harness)
    %{group | form: agent_form(group.id, params), error: error}
  end

  # The model the form asks for: one from the list, or the name typed in.
  defp model_param(%{"model" => @other} = params) do
    case String.trim(params["model_name"] || "") do
      "" -> :missing
      name -> name
    end
  end

  defp model_param(params), do: params["model"]

  defp model_choices(group) do
    other =
      if group.custom?,
        do: [{"Another model", @other}],
        else: []

    [{default_label(group.configured.model), ""} | group.models] ++ other
  end

  # What "default" means at present: what AGENTS.md says, or the harness.
  defp default_label(nil), do: "Default (the harness chooses)"
  defp default_label(configured), do: "Default (#{configured}, from AGENTS.md)"

  defp note(:coordinator),
    do:
      "The agent you talk to, as opposed to the agents it starts for tasks. A conversation " <>
        "keeps the harness, model and effort it was started with, so a change here applies " <>
        "from the next conversation. Use Reset conversation on the front page to start one."

  defp note(:tasks),
    do:
      "The agents that tasks run in. The next task started without a harness, model or " <>
        "effort of its own uses these. Tasks that are already running are not changed."

  # What the conversation in progress was started with, which a change
  # here does not touch.
  defp state(:coordinator) do
    case Sessions.coordinator() do
      %{harness: harness, model: model, effort: effort} ->
        "The conversation in progress was started in the #{harness} harness, with " <>
          "#{launched(model, "model")} and #{launched(effort, "effort")}."

      nil ->
        "No conversation is in progress."
    end
  end

  defp state(:tasks),
    do:
      "A task Joseph starts in another harness uses the model and effort saved here for " <>
        "that harness."

  defp launched(nil, what), do: "the harness's own choice of #{what}"
  defp launched(value, what), do: "#{what} #{value}"

  defp assign_archive(socket) do
    days = Integer.to_string(Preferences.archive_days())
    after_days = Integer.to_string(Preferences.archive_after_days())

    socket
    |> assign(:archive_form, to_form(%{"days" => days}, as: :archive))
    |> assign(:archive_after_form, to_form(%{"days" => after_days}, as: :archive_after))
  end

  defp assign_progress(socket) do
    assign(socket, :progress_form, to_form(%{"level" => Preferences.progress()}, as: :progress))
  end

  defp assign_voice(socket) do
    voice = Speech.voice()

    assign(socket,
      voice: voice,
      voice_form: to_form(%{"name" => voice}, as: :voice),
      voices: Enum.map(Speech.voices(), &{Speech.label(&1), &1})
    )
  end

  defp progress_choices do
    [
      {"off", "Off",
       "Joseph hears nothing of progress. You still hear when a task ends or needs you."},
      {"important", "Important only",
       "Joseph passes on notes a task marks as important, such as a change of plan, and " <>
         "tells you when a task has worked a long time with no note. This is the default."},
      {"all", "Everything",
       "As important only, and Joseph also gets every routine note, a few minutes' " <>
         "worth at a time, and gives you a line when there is something new."}
    ]
  end

  defp saved_text(:coordinator), do: "Saved. It applies from the next conversation."
  defp saved_text(:tasks), do: "Saved. It applies from the next task."

  defp capitalise(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # What the page says of the app's connection, from what the app says
  # (`app`, and the device the server told it its key is for) and what the server
  # holds for this device (`status`). The two can differ: after a new
  # login the app still has the key of the device it was before.
  defp phone_view("failed", _app_device, _device, _status), do: :failed
  defp phone_view("off", _app_device, _device, _status), do: :off
  defp phone_view("on", _app_device, _device, nil), do: :stale
  # Until the app has connected once, it does not know its device.
  defp phone_view("on", nil, _device, %{connected: true}), do: :connected
  defp phone_view("on", nil, _device, _status), do: :waiting
  defp phone_view("on", id, %{id: id}, %{connected: true}), do: :connected
  defp phone_view("on", id, %{id: id}, _status), do: :waiting
  defp phone_view("on", _app_device, _device, _status), do: :stale
  defp phone_view(_app, _app_device, _device, _status), do: nil

  defp phone_text(:off, _status),
    do:
      "The app can keep a connection to Joseph open while it is closed, for what it does " <>
        "in the background. Android shows a permanent notification while it is on."

  defp phone_text(:connected, _status), do: "Connected since"

  defp phone_text(:waiting, %{connected_at: nil}),
    do: "Waiting for the app to connect."

  defp phone_text(:waiting, _status),
    do: "Not connected at the moment. The app keeps trying. It last connected"

  defp phone_text(:stale, _status),
    do: "The app's connection belongs to an earlier login on this phone. Connect it again."

  defp phone_text(:failed, _status), do: "The phone could not set the connection up. Try again."
  defp phone_text(nil, _status), do: ""

  # The name of the phone Joseph asks where it is, when that is another
  # device's app and not this one's (`Joseph.Phone.Location.phone/0`).
  defp location_other(view, %{id: id}) when view in [:connected, :waiting] do
    case Joseph.Phone.Location.phone() do
      {%{device_id: ^id}, _device} -> nil
      {_key, device} -> device.name
      nil -> nil
    end
  end

  defp location_other(_view, _device), do: nil

  # The switch covers the quick lane's weather too, which no notification
  # tells of (`Joseph.Phone.Location.nearby/2`).
  @weather_reads "Asking the locked phone about the weather, where the server offers " <>
                   "quick answers, also reads it, to about a kilometre and for the " <>
                   "forecast only. That shows no notification, and it works with " <>
                   "notifications blocked."

  # Whether Joseph may ask where the phone is (`Joseph.Phone.Location`),
  # as the app says: the switch is on the phone.
  defp location_text("on"),
    do:
      "On. Joseph may ask where this phone is, and the phone shows a notification " <>
        "each time it does. " <> @weather_reads

  defp location_text("permission"),
    do:
      "On, but Android does not let the app read the location. Allow it for Joseph in " <>
        "the phone's settings."

  defp location_text("background"),
    do:
      "On, but Android lets the app read the location only while it is open. Set it to " <>
        "\"Allow all the time\" in the phone's settings for Joseph."

  defp location_text("notifications"),
    do:
      "On, but Android does not let the app show notifications, or the \"Phone access\" " <>
        "kind is blocked. The phone gives Joseph its location only when it can show you that " <>
        "it was read, so allow them for Joseph in the phone's settings. " <> @weather_reads

  defp location_text(_off),
    do:
      "Off. Turned on, Joseph asks where this phone is only when you ask for something " <>
        "that needs it, at most once a minute and a few times an hour, and the phone shows " <>
        "a notification each time. " <>
        @weather_reads <>
        " Nothing is tracked, and the server keeps no record of " <>
        "where the phone was. A place Joseph is given is in what Joseph has read, though: " <>
        "it goes to the model Joseph runs on and stays in Joseph's transcript on the " <>
        "server, and what Joseph then says about it stays in the conversation like any " <>
        "other message."

  # Where the phone last said adb is reached on it (`Joseph.Phone.Adb`).
  defp adb_text(%{port: nil}), do: "The phone found no adb listening, as it said at"

  defp adb_text(%{kind: "tcp"} = adb),
    do: "adb is reached at #{Joseph.Phone.Adb.target(adb)}, a fixed port, as the phone said at"

  defp adb_text(adb),
    do:
      "adb is reached at #{Joseph.Phone.Adb.target(adb)}, by Wireless debugging, " <>
        "as the phone said at"

  # What the app said of the phone's screen lock, for the assistant
  # gesture (`Joseph.Phone.Unlock`). An app from before it said anything
  # gets no line.
  defp lock_text(%{lock_secure: false}),
    do:
      "This phone has no screen lock with a PIN, a pattern or a password, so the " <>
        "assistant gesture sends what it hears without an unlock."

  defp lock_text(%{unlock: true}),
    do:
      "Words the assistant gesture hears over the lock screen are sent only once " <>
        "Android confirms to the server that the phone is unlocked."

  defp lock_text(%{lock_secure: true}),
    do:
      "This phone cannot confirm an unlock to the server, which needs Android 15, " <>
        "so for the assistant gesture the app's own word is taken."

  defp lock_text(_status), do: nil

  defp phone_time(:connected, %{connected_at: at}), do: at
  defp phone_time(:waiting, %{connected_at: at}), do: at
  defp phone_time(_view, _status), do: nil

  defp push_text(nil), do: "Checking what this browser can do."

  defp push_text("on"),
    do: "On. Joseph tells you here when it has something to say or a task needs your decision."

  defp push_text("off"),
    do: "Off. Turn them on to hear from Joseph when this page is not open."

  defp push_text("denied"),
    do:
      "This browser has blocked notifications for Joseph. Allow them in the browser's site settings, then come back."

  defp push_text("insecure"),
    do:
      "Browsers only allow notifications on a page loaded over HTTPS (or from localhost). Put Joseph behind HTTPS to use them."

  defp push_text("install"),
    do:
      "On an iPhone or iPad, add Joseph to the Home Screen first (Share, then Add to Home Screen) and turn notifications on from there."

  defp push_text("unsupported"), do: "This browser does not support notifications."

  # In the Android app the section is drawn from `app_push/4`.
  defp push_text("app"), do: ""

  defp push_text("refused"),
    do:
      "This browser has notifications on, but the server did not accept its subscription, so none arrive here. Turn them on again."

  defp push_text("failed"), do: "Turning notifications on did not work. Try again."
  defp push_text(_other), do: "Off."

  # How notifications stand in the Android app, or `nil` in a browser.
  # They arrive over the phone's own connection, so there has to be one,
  # the server has to be sending them (`status.notifications`), and
  # Android has to let the app show them (`allowed`, which the app
  # reports, `nil` until it has).
  defp app_push("app", view, status, allowed) do
    cond do
      view not in [:connected, :waiting] -> :unconnected
      not status.notifications -> :off
      allowed == false -> :blocked
      true -> :on
    end
  end

  defp app_push(_push_state, _view, _status, _allowed), do: nil

  defp app_push_text(:unconnected),
    do:
      "In the app, notifications arrive over this phone's own connection. " <>
        "Connect this phone below, and they are on."

  defp app_push_text(:off), do: "Off."

  defp app_push_text(:blocked),
    do:
      "Android does not let Joseph show notifications. Allow them for Joseph in the " <>
        "phone's settings, or ask Android again."

  defp app_push_text(:on),
    do:
      "On. Joseph tells you here when it has something to say or a task needs your " <>
        "decision. A notification clears itself once you have read the conversation on " <>
        "any device, or the decision is made."

  defp password_form do
    to_form(%{"current" => "", "password" => "", "confirmation" => ""}, as: :password)
  end

  defp field_class do
    "glass-input mt-1"
  end
end
