defmodule JosephWeb.SettingsLive do
  @moduledoc """
  The user's preferences: the optional password, and the browsers that are
  logged in.

  A browser that logged in with a link from `joseph login` may set, change
  or remove the password freely, because that link already shows access to
  the machine. A browser that logged in with the password has to give the
  password again to change or remove it.
  """

  use JosephWeb, :live_view

  alias Joseph.Auth
  alias Joseph.Push

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:push_state, nil)
      |> assign(:form, password_form())
      |> load()

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="mx-auto max-w-2xl space-y-6">
        <h1 class="text-lg font-semibold tracking-tight">Settings</h1>

        <section id="password" class="rounded-xl bg-base-100 p-5 ring-1 ring-base-300">
          <h2 class="text-sm font-semibold">Password</h2>
          <p class="mt-1 text-sm text-base-content/70">
            <span :if={@password?} id="password-state">
              A password is set. You can log in with it from any browser.
            </span>
            <span :if={!@password?} id="password-state">
              No password is set. The only way to log in is a link from <code class="rounded bg-base-200 px-1 py-0.5 text-xs">joseph login</code>,
              run on the machine Joseph runs on. Set a password to log in when you cannot reach that terminal.
            </span>
          </p>

          <.form for={@form} id="password-form" phx-submit="set_password" class="mt-4 space-y-3">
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
              <p class="mt-1 text-xs text-base-content/60">At least 10 characters.</p>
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
                data-confirm="Remove the password? Logging in will need a link from the terminal again."
              >
                Remove password
              </.action>
            </div>
          </.form>
        </section>

        <section
          id="notifications"
          phx-hook="Notifications"
          class="rounded-xl bg-base-100 p-5 ring-1 ring-base-300"
        >
          <h2 class="text-sm font-semibold">Notifications on this device</h2>
          <p id="push-state" class="mt-1 text-sm text-base-content/70">{push_text(@push_state)}</p>
          <div class="mt-3 flex gap-2">
            <.action
              :if={@push_state in ["off", "failed"]}
              id="push-enable"
              variant="primary"
              phx-click="push_enable"
            >
              <.icon name="hero-bell" class="size-4" /> Turn on notifications
            </.action>
            <.action :if={@push_state == "on"} id="push-test" phx-click="push_test">
              Send a test
            </.action>
            <.action
              :if={@push_state == "on"}
              id="push-disable"
              variant="danger"
              phx-click="push_disable"
            >
              Turn off
            </.action>
          </div>
        </section>

        <section id="devices" class="rounded-xl bg-base-100 p-5 ring-1 ring-base-300">
          <h2 class="text-sm font-semibold">Logged-in browsers</h2>
          <ul class="mt-3 divide-y divide-base-300">
            <li
              :for={device <- @devices}
              id={"device-#{device.id}"}
              class="flex items-center gap-3 py-2.5 text-sm"
            >
              <.icon name="hero-computer-desktop" class="size-5 text-base-content/50" />
              <div class="min-w-0">
                <p class="truncate font-medium">
                  {device.name}
                  <span
                    :if={device.id == @current_device.id}
                    class="ml-1 rounded-full bg-primary/15 px-2 py-0.5 text-xs font-normal text-primary"
                  >
                    this browser
                  </span>
                </p>
                <p class="text-xs text-base-content/60">
                  Logged in with {if device.method == "link", do: "a link", else: "the password"} ·
                  last used
                  <.clock
                    id={"device-#{device.id}-seen"}
                    at={device.last_seen_at || device.inserted_at}
                  />
                </p>
              </div>
              <.action
                :if={device.id != @current_device.id}
                id={"revoke-#{device.id}"}
                variant="danger"
                class="ml-auto"
                phx-click="revoke"
                phx-value-id={device.id}
                data-confirm={"Log out #{device.name}?"}
              >
                Log out
              </.action>
              <.link
                :if={device.id == @current_device.id}
                href={~p"/logout"}
                method="delete"
                id="logout"
                class="ml-auto inline-flex items-center justify-center gap-1.5 rounded-md bg-base-100 px-3 py-1.5 text-sm font-medium ring-1 ring-base-300 transition duration-150 hover:bg-base-200 active:scale-[0.98]"
              >
                <.icon name="hero-arrow-right-start-on-rectangle-mini" class="size-4" /> Log out
              </.link>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("set_password", %{"password" => params} = all, socket) do
    remove? = all["remove"] == "true"

    current_ok? =
      not socket.assigns.needs_current? or Auth.password_valid?(params["current"] || "")

    result =
      cond do
        not current_ok? ->
          {:error, "The current password is not right."}

        remove? ->
          Auth.remove_password()

        params["password"] != params["confirmation"] ->
          {:error, "The two passwords are not the same."}

        true ->
          Auth.set_password(params["password"] || "")
      end

    socket =
      case result do
        :ok ->
          message =
            if remove?, do: "The password has been removed.", else: "The password has been set."

          socket |> put_flash(:info, message) |> assign(:form, password_form()) |> load()

        {:error, {:too_short, length}} ->
          assign(socket, :password_error, "The password needs at least #{length} characters.")

        {:error, message} ->
          assign(socket, :password_error, message)
      end

    {:noreply, socket}
  end

  # The browser reports what it can do: "on", "off", or why not.
  def handle_event("push_state", %{"state" => state}, socket) do
    device = socket.assigns.current_device
    # A browser that has lost its subscription is no use to send to.
    if state != "on" and Push.subscribed?(device), do: Push.unsubscribe(device)
    {:noreply, assign(socket, :push_state, state)}
  end

  def handle_event("push_enable", _params, socket) do
    {:noreply, push_event(socket, "push:enable", %{key: Push.public_key()})}
  end

  def handle_event("push_subscribed", subscription, socket) do
    case Push.subscribe(socket.assigns.current_device, subscription) do
      :ok -> {:noreply, assign(socket, :push_state, "on")}
      {:error, _} -> {:noreply, assign(socket, :push_state, "failed")}
    end
  end

  def handle_event("push_disable", _params, socket) do
    {:noreply, push_event(socket, "push:disable", %{})}
  end

  def handle_event("push_unsubscribed", _params, socket) do
    Push.unsubscribe(socket.assigns.current_device)
    {:noreply, assign(socket, :push_state, "off")}
  end

  def handle_event("push_test", _params, socket) do
    notification = %{
      title: "Joseph",
      body: "Notifications work on this device.",
      url: "/settings",
      tag: "test"
    }

    socket =
      case Push.notify(notification, device: socket.assigns.current_device) do
        0 ->
          put_flash(
            socket,
            :error,
            "The push service did not accept the test. See the server log."
          )

        _ ->
          put_flash(socket, :info, "Sent. It should arrive in a moment.")
      end

    {:noreply, socket}
  end

  def handle_event("revoke", %{"id" => id}, socket) do
    if id != socket.assigns.current_device.id, do: Auth.revoke_device(id)
    {:noreply, load(socket)}
  end

  defp load(socket) do
    password? = Auth.password_set?()

    socket
    |> assign(:password?, password?)
    |> assign(:password_error, nil)
    |> assign(:needs_current?, password? and socket.assigns.current_device.method == "password")
    |> assign(:devices, Auth.list_devices())
  end

  defp push_text(nil), do: "Checking what this browser can do."

  defp push_text("on"),
    do:
      "On. Joseph tells you here when the coordinator has something to say or a task needs your decision."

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
  defp push_text("failed"), do: "Turning notifications on did not work. Try again."
  defp push_text(_other), do: "Off."

  defp password_form do
    to_form(%{"current" => "", "password" => "", "confirmation" => ""}, as: :password)
  end

  defp field_class do
    "mt-1 w-full rounded-lg bg-base-200 px-3 py-2 text-sm outline-none ring-1 ring-base-300 transition focus:bg-base-100 focus:ring-primary"
  end
end
