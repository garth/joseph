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

  slot :actions, doc: "a page's own buttons, shown in the header after the settings link"
  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <div
      id="app"
      phx-hook="Visibility"
      class={if(@fill, do: "app-fill overflow-hidden", else: "flex min-h-dvh flex-col")}
    >
      <%!-- Tells the server whether the user is using this page (assets/js/activity.js). --%>
      <div id="activity" phx-hook="Activity" hidden></div>
      <%!-- The header is a bar of glass that floats clear of the page's
      edges, and the page scrolls under it. In Chromium its rim bends what
      is behind it (the GlassRefract hook, assets/js/glass.js). --%>
      <header class="app-bar">
        <div
          id="app-bar"
          phx-hook="GlassRefract"
          data-glass-lens="--app-bar-lens"
          data-glass-bezel="14"
          data-glass-strength="22"
          class="glass glass-bar glass-shine glass-refract mx-auto flex h-14 w-full max-w-[calc(80rem-2*var(--app-gutter))] items-center gap-1 pl-4 pr-2"
        >
          <.link
            navigate={~p"/"}
            id="nav-home"
            class="group mr-auto flex items-center gap-2 rounded-full font-semibold tracking-tight focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-primary"
          >
            <img
              src={~p"/icons/icon.svg"}
              alt=""
              class="size-7.5 transition group-hover:rotate-6 motion-reduce:transition-none"
            /> Joseph
          </.link>
          <.link
            navigate={~p"/schedules"}
            id="nav-schedules"
            title="Schedules"
            class="glass-btn glass-btn-quiet glass-btn-icon"
          >
            <.icon name="hero-clock" class="size-5" />
            <span class="sr-only">Schedules</span>
          </.link>
          <.link
            navigate={~p"/memory"}
            id="nav-memory"
            title="Memory"
            class="glass-btn glass-btn-quiet glass-btn-icon"
          >
            <.icon name="hero-light-bulb" class="size-5" />
            <span class="sr-only">Memory</span>
          </.link>
          <.link
            navigate={~p"/usage"}
            id="nav-usage"
            title="Usage"
            class="glass-btn glass-btn-quiet glass-btn-icon"
          >
            <.icon name="hero-chart-bar" class="size-5" />
            <span class="sr-only">Usage</span>
          </.link>
          <.link
            navigate={~p"/settings"}
            id="nav-settings"
            title="Settings"
            class="glass-btn glass-btn-quiet glass-btn-icon"
          >
            <.icon name="hero-cog-6-tooth" class="size-5" />
            <span class="sr-only">Settings</span>
          </.link>
          <%!-- After the settings link, so that the dashboard's tasks button
          is at the edge its panel slides in from. --%>
          {render_slot(@actions)}
        </div>
      </header>

      <main class={["app-main mx-auto w-full max-w-7xl", !@fill && "flex-1"]}>
        {render_slot(@inner_block)}
      </main>
    </div>

    <.flash_group flash={@flash} />
    """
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
