defmodule JosephWeb.FilesController do
  @moduledoc """
  Serves what a session's agent has put in its files area
  (`Joseph.Files`), to logged-in browsers only.

  An agent writes these files, and it may have been led astray by
  something it read. They are served from the same address as the app, so
  each response is sandboxed: the browser treats the file as coming from
  nowhere, and a page among them cannot use the user's login, read the
  app's pages or act in it. Scripts inside such a page still run, so a
  report can draw its charts.

  A request may ask for part of a file with a `Range` header, which is
  how a browser moves about in a video.

  The login is checked when a request starts, and a large file can take
  long to send, so the process also listens for the device being logged
  out and sends no more of the file after that.
  """

  use JosephWeb, :controller

  alias Joseph.{Auth, Files}

  def show(conn, %{"session_id" => session_id, "path" => segments} = params) do
    case Files.open(session_id, segments) do
      {:ok, file} ->
        try do
          serve(conn, file, params)
        after
          Files.close(file)
        end

      :error ->
        conn |> put_status(:not_found) |> text("There is no such file.")
    end
  end

  defp serve(conn, %{name: name, size: size} = file, params) do
    conn =
      conn
      |> as_download(name, params["download"])
      |> put_resp_content_type(MIME.from_path(name), nil)
      |> put_resp_header("content-security-policy", "sandbox allow-scripts allow-popups")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "private, no-cache")
      |> put_resp_header("accept-ranges", "bytes")

    case range(get_req_header(conn, "range"), size) do
      :whole ->
        send_part(conn, 200, file, 0, size)

      {first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_part(206, file, first, last - first + 1)

      :unsatisfiable ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> send_resp(416, "")
    end
  end

  # The bytes go out from the handle `Files.open/2` checked, never by
  # opening the path again, which could lead somewhere else by then. The
  # length is the one the file had when it was opened: a file that grows
  # is cut there, and one that shrinks ends the connection, since the
  # length has gone out already.
  @chunk 256 * 1024

  defp send_part(conn, status, _file, _first, 0), do: send_resp(conn, status, "")

  defp send_part(conn, status, file, first, count) do
    device = conn.assigns.current_device.id
    topic = Auth.live_socket_id(device)
    # Subscribed first and checked after, so that a logout since the
    # request was let in is seen one way or the other.
    :ok = JosephWeb.Endpoint.subscribe(topic)

    try do
      unless Auth.active_device?(device), do: logged_out!(file)

      conn
      |> put_resp_header("content-length", Integer.to_string(count))
      |> send_chunked(status)
      |> stream(file, first, count)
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
  defp logged_out!(file),
    do: raise("the device was logged out while #{file.name} was being sent")

  defp stream(conn, _file, _at, 0), do: conn

  defp stream(conn, file, at, left) do
    if logged_out?(), do: logged_out!(file)

    case Files.pread(file, at, min(left, @chunk)) do
      {:ok, bytes} ->
        case chunk(conn, bytes) do
          {:ok, conn} -> stream(conn, file, at + byte_size(bytes), left - byte_size(bytes))
          {:error, _closed} -> conn
        end

      other ->
        raise "#{file.name} became shorter while it was being sent (#{inspect(other)})"
    end
  end

  # The part of a file of `size` bytes that a Range header asks for. Only
  # a single range is honoured; anything else gets the whole file.
  defp range(["bytes=" <> spec], size) do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, String.trim(spec)) do
      [_, "", ""] ->
        :whole

      # The last so many bytes.
      [_, "", count] ->
        count = String.to_integer(count)
        if count == 0 or size == 0, do: :unsatisfiable, else: {max(size - count, 0), size - 1}

      [_, first, last] ->
        first = String.to_integer(first)
        last = if last == "", do: size - 1, else: min(String.to_integer(last), size - 1)
        if first >= size or first > last, do: :unsatisfiable, else: {first, last}

      nil ->
        :whole
    end
  end

  defp range(_header, _size), do: :whole

  # `?download=1` makes the browser save the file in place of showing it.
  defp as_download(conn, _name, nil), do: conn

  defp as_download(conn, name, _download) do
    name = String.replace(name, ~r/[^\w.\- ]/u, "_")
    put_resp_header(conn, "content-disposition", ~s(attachment; filename="#{name}"))
  end
end
