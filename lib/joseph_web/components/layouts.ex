defmodule JosephWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use JosephWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :fill, :boolean,
    default: false,
    doc: "makes the page as tall as the screen, for a page that scrolls inside itself"

  attr :page, :atom,
    default: nil,
    values: [nil, :home, :history],
    doc: "which page of the menu this is, marked as the current one there"

  slot :actions, doc: "a page's own buttons, shown in the header after the settings button"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <div
      id="app"
      class={if(@fill, do: "app-fill overflow-hidden", else: "flex min-h-dvh flex-col")}
    >
      <%!-- Tells the server whether this page is on screen (Visibility in
      assets/js/hooks.js). LiveView locks a hook's element while one of its
      events waits for the reply, and keeps the server's changes to what is
      inside it until then. So this hook, like the two below, has an empty
      element of its own and is never put on one that holds the page. --%>
      <div id="visibility" phx-hook="Visibility" hidden></div>
      <%!-- Tells the server whether the user is using this page (assets/js/activity.js). --%>
      <div id="activity" phx-hook="Activity" hidden></div>
      <%!-- Ties this browser's push subscription to the device it is
      logged in as now (assets/js/notifications.js). --%>
      <div id="push-claim" phx-hook="PushClaim" hidden></div>
      <%!-- The header is a bar of glass that floats clear of the page's
      edges, and the page scrolls under it. In Chromium its rim bends what
      is behind it (the GlassRefract hook, assets/js/glass.js). --%>
      <header class="app-bar">
        <div
          id="app-bar"
          phx-hook="GlassRefract"
          data-glass-bezel="14"
          data-glass-strength="22"
          class="glass glass-bar glass-shine glass-refract mx-auto flex h-14 w-full max-w-[calc(80rem-2*var(--app-gutter))] items-center gap-1 pl-2 pr-2 sm:pl-4"
        >
          <%!-- Below the sm width the header keeps only the Joseph icon (home,
          the conversation), the server's meters, the usage button and the
          page's own buttons, and this button opens the menu with the rest
          (app_menu/1). The icon stays so that one tap goes back to the
          conversation from any page. --%>
          <button
            type="button"
            id="nav-menu"
            aria-label="Menu"
            aria-haspopup="dialog"
            aria-controls="app-menu"
            aria-expanded="false"
            title="Menu"
            phx-click={open_menu()}
            class="glass-btn glass-btn-quiet glass-btn-icon sm:hidden"
          >
            <.icon name="hero-bars-3" class="size-5" />
          </button>
          <.link
            navigate={~p"/"}
            id="nav-home"
            aria-label="Joseph, back to conversation"
            aria-current={@page == :home && "page"}
            class={[
              "group mr-auto flex shrink-0 items-center gap-2 rounded-full font-semibold tracking-tight focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-primary"
            ]}
          >
            <img
              src={~p"/icons/icon.svg"}
              alt=""
              class="size-7.5 transition group-hover:rotate-6 motion-reduce:transition-none"
            />
            <span class="hidden sm:inline">Joseph</span>
          </.link>
          <%!-- The host's CPU and memory. --%>
          <.live_component module={JosephWeb.ServerStatusComponent} id="server-status" />
          <%!-- The widgets button, which opens the widgets over the page and
          carries a dot while one has changed since the user last looked. --%>
          <.live_component module={JosephWeb.WidgetsComponent} id="widgets-menu" />
          <%!-- The workspaces button, which opens the list of workspaces
          over the page. Below the sm width the menu opens it instead. --%>
          <.live_component module={JosephWeb.WorkspacesComponent} id="workspaces-menu" />
          <%!-- The schedules button, with the next firing beside the clock,
          which opens the schedules overlay; the overlay is drawn by the
          component after it, which has no button of its own. --%>
          <.live_component module={JosephWeb.NextScheduleComponent} id="next-schedule" />
          <.live_component module={JosephWeb.SchedulesComponent} id="schedules-menu" />
          <%!-- The memory button, which opens what Joseph remembers over the
          page. Below the sm width the menu opens it instead. --%>
          <.live_component module={JosephWeb.MemoryComponent} id="memories-menu" />
          <%!-- The history button, which opens the list of conversations
          over the page. Below the sm width the menu opens it instead. --%>
          <.live_component module={JosephWeb.HistoryComponent} id="history-menu" />
          <%!-- The usage button, which opens its panel over the page. --%>
          <.live_component module={JosephWeb.UsageComponent} id="usage-menu" />
          <%!-- The settings button, which opens the settings over the page.
          Below the sm width the menu opens it instead. --%>
          <.live_component module={JosephWeb.SettingsComponent} id="settings-menu" />
          <%!-- After the settings button, so that the dashboard's tasks
          button is at the edge its panel slides in from. --%>
          {render_slot(@actions)}
        </div>
      </header>

      <main class={["app-main mx-auto w-full max-w-7xl", !@fill && "flex-1"]}>
        {render_slot(@inner_block)}
      </main>
    </div>

    <.app_menu page={@page} />

    <.flash_group flash={@flash} />
    """
  end

  # The menu a phone opens from the header: a drawer that slides in from
  # the left over a scrim, with a link to every page. It sits outside the
  # header, whose glass would clip it and become the box it is placed in.
  # It opens and closes in the browser. The focus goes into it when it
  # opens, stays inside it while it is open (focus_wrap) and goes back to
  # the menu button when it closes; the scrim, Esc, the close button and
  # each link close it. Esc is a window key, so the command runs only when
  # the menu is open, through its data-close.
  attr :page, :atom, default: nil

  defp app_menu(assigns) do
    ~H"""
    <div
      id="app-menu-backdrop"
      phx-hook="AppMenu"
      aria-hidden="true"
      phx-click={close_menu()}
      class={[
        "glass-scrim invisible fixed inset-0 z-50 opacity-0 sm:hidden",
        "transition-[opacity,visibility] duration-200 motion-reduce:transition-none",
        "data-[open]:visible data-[open]:opacity-100"
      ]}
    >
    </div>
    <.focus_wrap
      id="app-menu"
      role="dialog"
      aria-modal="true"
      aria-labelledby="app-menu-title"
      tabindex="-1"
      data-side="left"
      data-close={close_menu()}
      phx-window-keydown={JS.exec("data-close", to: "#app-menu[data-open]")}
      phx-key="Escape"
      class={[
        "app-menu glass glass-sheet sm:hidden",
        "invisible fixed inset-y-0 left-0 z-50 flex w-[min(20rem,85vw)] flex-col -translate-x-full",
        "transition-[translate,visibility] duration-200 motion-reduce:transition-none",
        "data-[open]:visible data-[open]:translate-x-0 data-[open]:transition-[translate]"
      ]}
    >
      <div class="flex items-center gap-2 pb-3 pl-2">
        <img src={~p"/icons/icon.svg"} alt="" class="size-7.5" />
        <h2 id="app-menu-title" class="mr-auto font-semibold tracking-tight">Joseph</h2>
        <button
          type="button"
          id="app-menu-close"
          aria-label="Close menu"
          title="Close menu"
          phx-click={close_menu()}
          class="glass-btn glass-btn-quiet glass-btn-icon"
        >
          <.icon name="hero-x-mark" class="size-5" />
        </button>
      </div>
      <nav aria-label="Pages" class="min-h-0 flex-1 overflow-y-auto overscroll-contain">
        <ul class="flex flex-col gap-1">
          <li>
            <.menu_link id="menu-home" navigate={~p"/"} icon="hero-home" current={@page == :home}>
              Home
            </.menu_link>
          </li>
          <li>
            <%!-- LiveDashboard is a live_session of its own, so this is a
            whole page load. --%>
            <.menu_link id="menu-server-status" href={~p"/dashboard/live"} icon="hero-cpu-chip">
              Server status
            </.menu_link>
          </li>
          <li>
            <%!-- The same live schedule as the header's button (on_mount in
            JosephWeb.NextScheduleComponent feeds both), which opens the
            schedules overlay. --%>
            <.live_component
              module={JosephWeb.NextScheduleComponent}
              id="menu-next-schedule"
              variant={:menu}
              on_choose={close_menu()}
            />
          </li>
          <li>
            <%!-- Opens the workspaces overlay, whose button the header
            has no room for at this width. --%>
            <button
              type="button"
              id="menu-workspaces"
              aria-haspopup="dialog"
              phx-click={close_menu() |> JS.push("open", target: "#workspaces-menu")}
              class="app-menu-link w-full text-left"
            >
              <.icon name="hero-folder-open" class="size-5 shrink-0" />
              <span>Workspaces</span>
            </button>
          </li>
          <li>
            <button
              type="button"
              id="menu-memory"
              aria-haspopup="dialog"
              phx-click={close_menu() |> JS.push("open", target: "#memories-menu")}
              class="app-menu-link w-full text-left"
            >
              <.icon name="hero-light-bulb" class="size-5 shrink-0" />
              <span>Memory</span>
            </button>
          </li>
          <li>
            <%!-- Opens the history overlay, as the workspaces item opens
            its own. --%>
            <button
              type="button"
              id="menu-history"
              aria-haspopup="dialog"
              phx-click={close_menu() |> JS.push("open", target: "#history-menu")}
              class="app-menu-link w-full text-left"
            >
              <.icon name="hero-chat-bubble-left-right" class="size-5 shrink-0" />
              <span>History</span>
            </button>
          </li>
          <li>
            <button
              type="button"
              id="menu-settings"
              aria-haspopup="dialog"
              phx-click={close_menu() |> JS.push("open", target: "#settings-menu")}
              class="app-menu-link w-full text-left"
            >
              <.icon name="hero-cog-6-tooth" class="size-5 shrink-0" />
              <span>Settings</span>
            </button>
          </li>
        </ul>
      </nav>
    </.focus_wrap>
    """
  end

  attr :id, :string, required: true
  attr :navigate, :string, default: nil
  attr :href, :string, default: nil
  attr :icon, :string, required: true
  attr :current, :boolean, default: false
  slot :inner_block, required: true

  defp menu_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      href={@href}
      aria-current={@current && "page"}
      phx-click={close_menu()}
      class="app-menu-link"
    >
      <.icon name={@icon} class="size-5 shrink-0" />
      <span>{render_slot(@inner_block)}</span>
    </.link>
    """
  end

  # The menu opens and closes in the browser, so it answers at once.
  defp open_menu do
    %JS{}
    |> JS.set_attribute({"data-open", "true"}, to: "#app-menu")
    |> JS.set_attribute({"data-open", "true"}, to: "#app-menu-backdrop")
    |> JS.set_attribute({"aria-expanded", "true"}, to: "#nav-menu")
    |> JS.push_focus(to: "#nav-menu")
    |> JS.focus(to: "#app-menu-close")
  end

  defp close_menu do
    %JS{}
    |> JS.remove_attribute("data-open", to: "#app-menu")
    |> JS.remove_attribute("data-open", to: "#app-menu-backdrop")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#nav-menu")
    |> JS.pop_focus()
  end

  @doc "The layout of the pages a browser sees before it has logged in."
  attr :flash, :map, required: true
  slot :inner_block, required: true

  def auth(assigns) do
    ~H"""
    <main class="grid min-h-dvh place-items-center px-[max(1rem,env(safe-area-inset-left),env(safe-area-inset-right))] pt-[max(2.5rem,env(safe-area-inset-top))] pb-[max(2.5rem,env(safe-area-inset-bottom))]">
      <div class="glass glass-thick w-full max-w-sm p-6">
        <div class="mb-5 flex items-center gap-2 font-semibold tracking-tight">
          <img src={~p"/icons/icon.svg"} alt="" class="size-8" /> Joseph
        </div>
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("The connection to Joseph was lost")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Trying to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong on the server")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Trying to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end
end
