defmodule JosephWeb.StalePage do
  @moduledoc """
  `on_mount` for every page of a logged-in device: reloads a page whose
  JavaScript or CSS is older than the server's.

  A page loaded before an update keeps its old `app.js` when its LiveView
  reconnects to the new server, and the server then draws markup that the
  old script does not know. A hook added in the update never mounts, so a
  section it fills, such as the push-to-talk keys in the settings, stays
  empty until the user reloads. The Android app is hit most often, because
  it keeps its page open for days.

  The root layout marks `app.js` and `app.css` with `phx-track-static`, and
  `Phoenix.LiveView.static_changed?/1` compares what the page loaded with the
  server's cache manifest. When they differ, the page is sent to its own
  address again, which loads it in full. It happens once, on the connected
  mount after the update. What was typed in the message box is kept in
  localStorage (the `Composer` hook), so a reload loses nothing. A
  development server has no cache manifest, so it never reloads a page.
  """

  import Phoenix.LiveView

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) and static_changed?(socket) do
      {:cont, attach_hook(socket, :stale_page, :handle_params, &reload/3)}
    else
      {:cont, socket}
    end
  end

  defp reload(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)
    to = if query, do: "#{path || "/"}?#{query}", else: path || "/"
    {:halt, redirect(socket, to: to)}
  end
end
