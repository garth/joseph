defmodule JosephWeb.PageController do
  use JosephWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
