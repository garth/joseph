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
      class={["flex flex-col", if(@fill, do: "app-fill overflow-hidden", else: "min-h-dvh")]}
    >
      <%!-- Tells the server whether the user is using this page (assets/js/activity.js). --%>
      <div id="activity" phx-hook="Activity" hidden></div>
      <header class="sticky top-0 z-20 shrink-0 border-b border-base-300 bg-base-100/90 backdrop-blur">
        <div class="mx-auto flex h-12 w-full max-w-7xl items-center gap-4 px-4">
          <.link
            navigate={~p"/"}
            id="nav-home"
            class="group flex items-center gap-2 font-semibold tracking-tight"
          >
            <img
              src={~p"/icons/icon.svg"}
              alt=""
              class="size-7 transition group-hover:rotate-6"
            /> Joseph
          </.link>
          <div class="ml-auto flex items-center gap-1">
            <.link
              navigate={~p"/schedules"}
              id="nav-schedules"
              title="Schedules"
              class="grid size-9 place-items-center rounded-md text-base-content/70 transition hover:bg-base-200 hover:text-base-content"
            >
              <.icon name="hero-clock" class="size-5" />
              <span class="sr-only">Schedules</span>
            </.link>
            <.link
              navigate={~p"/settings"}
              id="nav-settings"
              title="Settings"
              class="grid size-9 place-items-center rounded-md text-base-content/70 transition hover:bg-base-200 hover:text-base-content"
            >
              <.icon name="hero-cog-6-tooth" class="size-5" />
              <span class="sr-only">Settings</span>
            </.link>
            <%!-- After the settings link, so that the dashboard's tasks button
            is at the edge its panel slides in from. --%>
            {render_slot(@actions)}
          </div>
        </div>
      </header>

      <main class={["mx-auto w-full max-w-7xl flex-1 px-4 py-4", @fill && "flex min-h-0 flex-col"]}>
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
    <main class="grid min-h-dvh place-items-center px-4 py-10">
      <div class="w-full max-w-sm">
        <div class="mb-4 flex items-center gap-2 font-semibold tracking-tight">
          <img src={~p"/icons/icon.svg"} alt="" class="size-8" /> Joseph
        </div>
        <div class="rounded-xl bg-base-100 p-6 shadow-sm ring-1 ring-base-300">
          {render_slot(@inner_block)}
        </div>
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
