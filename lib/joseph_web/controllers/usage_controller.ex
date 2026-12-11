defmodule JosephWeb.UsageController do
  @moduledoc """
  The old Usage page's address. Usage is a panel over every page now
  (`JosephWeb.UsageComponent`), so `/usage` leads to the dashboard with
  the panel open.
  """

  use JosephWeb, :controller

  def show(conn, _params), do: redirect(conn, to: ~p"/?usage=1")
end
