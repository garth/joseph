defmodule JosephWeb.RetiredPageController do
  @moduledoc """
  The addresses of pages that became overlays. Each leads to the
  dashboard with its overlay open, carrying over what the old address
  said, so that bookmarks and links in old messages still work:

  - `/usage` opens the usage panel (`?usage=1`).
  - `/settings` opens the settings (`?settings=1`) and keeps every other
    parameter.
  - `/history?q=&in=&page=` opens the list of conversations with that
    search and page (`JosephWeb.HistoryComponent.path/1`). A conversation
    is still read at `/history/<number>` (`JosephWeb.HistoryLive`).
  - `/schedules` opens the schedules overlay (`?schedules=1`), and
    `?schedule=<id>` opens that schedule in it. The old page's links to
    one schedule were `/schedules#schedule-<id>`: the fragment survives
    the redirect, and `assets/js/schedule_link.js` turns it into
    `schedule=<id>`.
  - `/memory?scope=&file=` opens the memory overlay on that scope and
    file (`?memory=1&memory_scope=&memory_file=`).

  A page retired later gets an action here and a route to it, and
  `overlay_path/3` builds its address. Its overlay's `on_mount/4` reads
  the parameters, as the settings and history overlays' do. A fragment
  needs nothing: a browser keeps it across a redirect whose address has
  none.
  """

  use JosephWeb, :controller

  def usage(conn, _params), do: redirect(conn, to: overlay_path("usage", %{}, %{}))
  def settings(conn, params), do: redirect(conn, to: overlay_path("settings", params, :all))
  def history(conn, params), do: redirect(conn, to: JosephWeb.HistoryComponent.path(params))

  def schedules(conn, params),
    do: redirect(conn, to: overlay_path("schedules", params, %{"schedule" => "schedule"}))

  def memory(conn, params) do
    renames = %{"scope" => "memory_scope", "file" => "memory_file"}
    redirect(conn, to: overlay_path("memory", params, renames))
  end

  @doc """
  The dashboard's address with the overlay `name` open (`?<name>=1`),
  and the old address's parameters: `:all` keeps every one, and a map of
  old names to new ones keeps only those, renamed (`%{"scope" =>
  "memory_scope"}`). An empty value is left out.

      iex> JosephWeb.RetiredPageController.overlay_path("memory", %{"scope" => "repo:x", "y" => "1"}, %{"scope" => "memory_scope"})
      "/?memory=1&memory_scope=repo%3Ax"
  """
  def overlay_path(name, params, keep) do
    kept =
      case keep do
        :all ->
          params |> Map.delete(name) |> Enum.sort()

        renames when is_map(renames) ->
          for {old, new} <- Enum.sort(renames),
              value = params[old],
              is_binary(value) and value != "",
              do: {new, value}
      end

    ~p"/?#{[{name, "1"} | kept]}"
  end
end
