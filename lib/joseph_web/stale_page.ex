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
  address again, fragment included, which loads it in full. It happens once,
  on the connected mount after the update. What was typed in the message
  box is kept (the `Composer` hook's `data-keep`), so a reload loses only
  files chosen and not yet sent. A development server has no cache
  manifest, so it never reloads a page.

  The address it is sent to has `_reloaded` in its query, set to the
  server's version (`version/1`, from the manifest). `app.js` takes it out
  of the address before it connects and hands it back as the connect
  param `reloaded` (`assets/js/stale_page.js`). A page that comes back with
  that version and still does not match the manifest is left as it is: a
  proxy or a cache still serving the old files would otherwise reload it
  for ever. An older script leaves `_reloaded` in the address, so the
  address is checked too.
  """

  import Phoenix.LiveView

  require Logger

  @param "_reloaded"

  def on_mount(:default, _params, _session, socket) do
    cond do
      not (connected?(socket) and static_changed?(socket)) ->
        {:cont, socket}

      get_connect_params(socket)["reloaded"] == version(socket) ->
        stale_again()
        {:cont, socket}

      true ->
        version = version(socket)
        {:cont, attach_hook(socket, :stale_page, :handle_params, &reload(&1, &2, &3, version))}
    end
  end

  defp reload(_params, uri, socket, version) do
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
