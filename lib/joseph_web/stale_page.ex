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
  server's cache manifest. When they differ, the page is loaded again in
  full, once, on the connected mount after the update. What was typed in
  the message box is kept (the `Composer` hook's `data-keep`), so a reload
  loses only files chosen and not yet sent. A development server has no
  cache manifest, so it never reloads a page.

  How it is reloaded depends on how old its script is (`action/2`):

    * A script from 19 December 2026 on sends the connect param
      `reloaded`, null on an ordinary load. Such a page is sent the event
      `joseph:reload` with the server's version (`version/1`), and
      `assets/js/stale_page.js` replaces the page with its own address as
      it is then, fragment included, so the reload adds nothing to the
      history and keeps a fragment set after the page was loaded.
    * An older script sends no `reloaded`, and kept the message box's
      text in a way the new one cannot sort out: one copy for all the
      tabs, and none on a task's page. When it rejoins a page already on
      screen (`_mounts` above 0, as after the server restarted for the
      update), it is left as it is, with what was typed. It is reloaded
      when it mounts a page of its own, after the user went to another
      page and the box was gone anyway, by a redirect to that page's
      address (`destination/2`). This is for the first update after
      those scripts and can go once no page runs one.

  The address it reloads to has `_reloaded` in its query, set to the
  server's version. `app.js` takes it out of the address before it
  connects and hands it back as `reloaded`. A page that comes back with
  that version and still does not match the manifest is left as it is: a
  proxy or a cache still serving the old files would otherwise reload it
  for ever. An older script leaves `_reloaded` in the address, so the
  address is checked too.
  """

  import Phoenix.LiveView

  require Logger

  @param "_reloaded"

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket) and static_changed?(socket) do
      version = version(socket)

      case action(get_connect_params(socket), version) do
        :reload ->
          {:cont, push_event(socket, "joseph:reload", %{version: version})}

        :redirect ->
          {:cont,
           attach_hook(socket, :stale_page, :handle_params, &redirect_to(&1, &2, &3, version))}

        :wait ->
          {:cont, socket}

        :stale_again ->
          stale_again()
          {:cont, socket}
      end
    else
      {:cont, socket}
    end
  end

  @doc """
  What to do with a page whose files are older than the server's
  `version`, by its connect params: `:reload` it (a script that takes the
  `joseph:reload` event), `:redirect` it, `:wait` while an older script's
  page is still the one it loaded, or leave it as `:stale_again` when it
  was reloaded for this version already.
  """
  def action(params, version) do
    cond do
      params["reloaded"] == version -> :stale_again
      Map.has_key?(params, "reloaded") -> :reload
      params["_mounts"] == 0 -> :redirect
      true -> :wait
    end
  end

  defp redirect_to(_params, uri, socket, version) do
    case destination(uri, version) do
      nil ->
        stale_again()
        {:cont, socket}

      to ->
        {:halt, redirect(socket, to: to)}
    end
  end

  defp stale_again do
    Logger.warning("A page reloaded for an update still has old assets; not reloading it again")
  end

  @doc """
  A short name for the server's assets, from the cache manifest of the
  socket's endpoint.
  """
  def version(socket) do
    socket.endpoint.config(:cache_static_manifest_latest)
    |> :erlang.phash2()
    |> Integer.to_string(36)
  end

  @doc """
  Where to send the page at `uri` to load it again for the assets of
  `version`: its own path, query and fragment, with `_reloaded` set to
  `version`. Nil when the address already says it was reloaded for
  `version`.
  """
  def destination(uri, version) do
    %URI{path: path, query: query, fragment: fragment} = URI.parse(uri)
    pairs = if query in [nil, ""], do: [], else: String.split(query, "&")
    {marks, others} = Enum.split_with(pairs, &(param_name(&1) == @param))

    if Enum.any?(marks, &(&1 == "#{@param}=#{version}")) do
      nil
    else
      query = Enum.join(others ++ ["#{@param}=#{version}"], "&")
      "#{path || "/"}?#{query}" <> if(fragment, do: "##{fragment}", else: "")
    end
  end

  defp param_name(pair), do: pair |> String.split("=", parts: 2) |> hd()
end
