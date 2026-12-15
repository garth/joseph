defmodule JosephWeb.HistoryController do
  @moduledoc """
  The old History list's address. The list of conversations is an
  overlay over every page now (`JosephWeb.HistoryComponent`), so
  `/history` leads to the dashboard with the overlay open, keeping a
  search (`q`, `in`) and a page (`page`) it was given. A conversation is
  still read at `/history/<number>` (`JosephWeb.HistoryLive`).
  """

  use JosephWeb, :controller

  def index(conn, params), do: redirect(conn, to: JosephWeb.HistoryComponent.path(params))
end
