defmodule Joseph.DeviceHelpers do
  @moduledoc """
  Devices that were last used around as long ago as logs one out
  (`Joseph.Auth.unused_days/0`), for the tests of what lets one in.
  """

  import Ecto.Query

  @limit 30 * 24 * 60 * 60

  @doc "Makes `device` last used just over 30 days ago, so that it is logged out."
  def unused(device), do: last_used(device, @limit + 1)

  @doc "Makes `device` last used just under 30 days ago, so that it is still logged in."
  def almost_unused(device), do: last_used(device, @limit - 60)

  @doc "Makes `device` last used `seconds` ago, and returns when that was."
  def last_used(device, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds)

    {1, _} =
      Joseph.Repo.update_all(from(d in Joseph.Auth.Device, where: d.id == ^device.id),
        set: [last_seen_at: at]
      )

    at
  end

  @doc "When `device` was last used, as the database has it."
  def last_used(device), do: Joseph.Repo.get!(Joseph.Auth.Device, device.id).last_seen_at

  @doc "Whether the database says `device` was used in the last few seconds."
  def just_used?(device), do: DateTime.diff(DateTime.utc_now(), last_used(device)) < 30
end
