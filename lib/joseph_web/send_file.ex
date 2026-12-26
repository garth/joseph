defmodule JosephWeb.SendFile do
  @moduledoc """
  Sends a file, or part of one, to a logged-in device in pieces, and stops
  when that device is logged out.

  The login is checked when a request starts, and a large file can take
  long to send. `Plug.Conn.send_file/3` leaves the whole of it to the
  kernel, which nothing can stop, so the request's process reads the file
  itself, listens for the logout and looks before each piece.
  """

  import Plug.Conn

  alias Joseph.Auth

  @chunk 256 * 1024

  @doc """
  Sends `count` bytes from `first` on, which `read` gives: a function of
  an offset and a length, as `Joseph.Files.pread/3` is of a file. `name` is
  what an error calls the file.

  `count` is taken from the size the file had when it was opened: a file
  that grows is cut there, and one that shrinks ends the connection, since
  the length has gone out already. So does a logout, with an error raised.
  """
  def send_part(conn, status, _name, _first, 0, _read), do: send_resp(conn, status, "")

  def send_part(conn, status, name, first, count, read) do
    device = conn.assigns.current_device.id
    topic = Auth.live_socket_id(device)
    # Subscribed first and checked after, so that a logout since the
    # request was let in is seen one way or the other.
    :ok = JosephWeb.Endpoint.subscribe(topic)

    try do
      unless Auth.active_device?(device), do: logged_out!(name)

      conn
      |> put_resp_header("content-length", Integer.to_string(count))
      |> send_chunked(status)
      |> stream(name, first, count, read)
    after
      # The connection's process goes on to its next request.
      JosephWeb.Endpoint.unsubscribe(topic)
      logged_out?()
    end
  end

  defp logged_out? do
    receive do
      %Phoenix.Socket.Broadcast{event: "disconnect"} -> true
    after
      0 -> false
    end
  end

  # The length has gone out already, so ending the connection is the only
  # way to say that the rest is not coming.
  defp logged_out!(name),
    do: raise("the device was logged out while #{name} was being sent")

  defp stream(conn, _name, _at, 0, _read), do: conn

  defp stream(conn, name, at, left, read) do
    if logged_out?(), do: logged_out!(name)

    case read.(at, min(left, @chunk)) do
      {:ok, bytes} ->
        case chunk(conn, bytes) do
          {:ok, conn} -> stream(conn, name, at + byte_size(bytes), left - byte_size(bytes), read)
          {:error, _closed} -> conn
        end

      other ->
        raise "#{name} became shorter while it was being sent (#{inspect(other)})"
    end
  end
end
