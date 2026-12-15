defmodule JosephWeb.SettingsController do
  @moduledoc """
  The old Settings page's address. The settings are an overlay over every
  page now (`JosephWeb.SettingsComponent`), so `/settings` leads to the
  dashboard with the overlay open, keeping any other parameters it was
  given.
  """

  use JosephWeb, :controller

  def index(conn, params), do: redirect(conn, to: JosephWeb.SettingsComponent.path(params))
end
