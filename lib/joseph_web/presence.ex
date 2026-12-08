defmodule JosephWeb.Presence do
  @moduledoc """
  Which devices have Joseph open, and what they are looking at.

  Each open page tracks itself under its device's ID, with the view it
  shows (`"dashboard"`, `"session:<id>"` or `"other"`) and whether the
  page is on screen or hidden behind another tab, app or a locked screen.
  The browser reports that as it changes.

  The first use is to hold back a notification from a device whose user
  is already looking at what it would announce.
  """

  use Phoenix.Presence, otp_app: :joseph, pubsub_server: Joseph.PubSub

  @topic "devices"

  @doc "Starts tracking the calling page for `device_id`."
  def track_page(device_id, view) do
    track(self(), @topic, device_id, %{view: view, visible: true})
  end

  @doc "Records whether the calling page is on screen."
  def set_visible(device_id, visible?) when is_boolean(visible?) do
    update(self(), @topic, device_id, &Map.put(&1, :visible, visible?))
  end

  @doc "Whether the device has one of `views` on screen now."
  def looking_at?(device_id, views) do
    @topic
    |> get_by_key(device_id)
    |> case do
      %{metas: metas} -> Enum.any?(metas, &(&1.visible and &1.view in views))
      _ -> false
    end
  end
end
