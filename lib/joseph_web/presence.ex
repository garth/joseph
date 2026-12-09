defmodule JosephWeb.Presence do
  @moduledoc """
  Which devices have Joseph open, what they are looking at, and whether
  the user is using any of them.

  Each open page tracks itself under its device's ID, with the view it
  shows (`"dashboard"`, `"session:<id>"` or `"other"`), whether the page
  is on screen or hidden behind another tab, app or a locked screen, and
  when the user last used it (`active_at`, in milliseconds of system
  time, or `nil` while that is not known). The browser reports these as
  they change (the Visibility and Activity hooks).

  A page is *active* while it is connected, on screen, and was used (a
  pointer, key or touch) within the idle window, `config :joseph,
  :idle_window` (two minutes by default). Window focus is not needed. A
  page that is hidden, or visible and untouched for longer than the
  window, is not active. A page that goes without a word stops being
  active when its last use is older than the window, or sooner, when its
  process ends and its entry leaves.

  The user is *present* while any page on any device is active. The
  notifier sends no push while they are present (`Joseph.Push.Notifier`),
  and a device that shows what a notification is about is not sent it
  even when they are away (`looking_at?/2`).
  """

  use Phoenix.Presence, otp_app: :joseph, pubsub_server: Joseph.PubSub

  @topic "devices"

  @doc "The PubSub topic the pages are tracked on, which carries `presence_diff`."
  def topic, do: @topic

  @doc "Starts tracking the calling page for `device_id`."
  def track_page(device_id, view) do
    track(self(), @topic, device_id, %{view: view, visible: true, active_at: nil})
  end

  @doc "Records whether the calling page is on screen."
  def set_visible(device_id, visible?) when is_boolean(visible?) do
    update(self(), @topic, device_id, &Map.put(&1, :visible, visible?))
  end

  @doc """
  Records what the browser says about the calling page: whether it is on
  screen, and how many milliseconds ago the user last used it (`nil` when
  it does not know, which leaves the time recorded before).
  """
  def report_activity(device_id, visible?, idle_ms, now \\ now())
      when is_boolean(visible?) and (is_nil(idle_ms) or is_integer(idle_ms)) do
    update(self(), @topic, device_id, fn meta ->
      meta = Map.put(meta, :visible, visible?)

      case idle_ms do
        nil -> meta
        idle -> Map.put(meta, :active_at, now - max(idle, 0))
      end
    end)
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

  @doc """
  Whether the user is using Joseph anywhere now.

  `{:active, views, until}` when at least one page is active: the views
  those pages show, and the time (milliseconds of system time) at which
  the last of them runs out of its idle window unless it is used again.
  `:away` when no page is active, and also when the pages cannot be read,
  so that a notification is sent when in doubt.
  """
  def activity(now \\ now()) do
    window = idle_window()

    active =
      for {_device, %{metas: metas}} <- list(@topic),
          meta <- metas,
          active_meta?(meta, now, window),
          do: meta

    case active do
      [] ->
        :away

      metas ->
        until = metas |> Enum.map(& &1.active_at) |> Enum.max() |> Kernel.+(window)
        {:active, metas |> Enum.map(& &1.view) |> Enum.uniq(), until}
    end
  rescue
    _ -> :away
  catch
    :exit, _ -> :away
  end

  @doc "Whether the user is using Joseph anywhere now (see `activity/1`)."
  def active?(now \\ now()), do: activity(now) != :away

  defp active_meta?(%{visible: true, active_at: at}, now, window) when is_integer(at),
    do: now - at <= window

  defp active_meta?(_meta, _now, _window), do: false

  @doc "How long after its last use a page stops counting as active, in milliseconds."
  def idle_window, do: Application.get_env(:joseph, :idle_window, :timer.minutes(2))

  @doc false
  def now, do: System.system_time(:millisecond)
end
