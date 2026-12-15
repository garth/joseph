defmodule JosephWeb.AppSocketController do
  @moduledoc """
  Where the Android app opens its own websocket (`JosephWeb.AppSocket`).

  The route is outside the `:browser` pipeline: there is no session to
  read and no forgery token to check, because the app proves who it is
  inside the websocket, with its key (`Joseph.Phone`). A browser has no
  business here, and every browser names the page's origin when it opens
  a websocket, so a request with an `Origin` header is refused. That
  keeps any web page, this server's own included, from opening one.
  """

  use JosephWeb, :controller

  def connect(conn, _params) do
    if get_req_header(conn, "origin") == [] do
      JosephWeb.AppSocket.upgrade(conn)
    else
      refuse(conn, 403, "This address is for the Joseph app, not for a browser.")
    end
  rescue
    # Not a websocket handshake.
    WebSockAdapter.UpgradeError -> refuse(conn, 400, "That is not a websocket request.")
  end

  defp refuse(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, message)
    |> halt()
  end
end
