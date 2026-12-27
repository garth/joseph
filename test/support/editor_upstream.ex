defmodule Joseph.EditorUpstream do
  @moduledoc """
  A stand-in for the editor in tests of `JosephWeb.EditorProxy`: a plug
  served on a Unix socket (`start/1`) that answers every request with a
  JSON account of what reached it, and takes a websocket upgrade with
  `Joseph.EditorUpstream.Echo`.

  A few paths answer otherwise, to try the proxy's handling of answers:
  `/vscode/set-cookie`, `/vscode/big`, `/vscode/no-content`,
  `/vscode/cut`, and `/vscode/held-first` and `/vscode/held-midway`,
  during which a device is logged out (the editor is held shut) before
  the answer begins or half way through it. `/vscode/logged-out-first`
  and `/vscode/logged-out-midway` log every device out at those moments
  and leave the editor open, and a websocket at `/vscode/held-handshake`
  or `/vscode/logged-out-handshake` does the same before the upgrade is
  answered. An answer has the type its path's ending names (`.html`,
  `.svg`, `.js`), as the editor's have, and a file under `static` says it
  may be cached by anyone, as the editor's package files do.
  """

  @behaviour Plug

  import Plug.Conn

  @doc """
  Serves the stand-in on a new Unix socket, points `config :joseph,
  :editor` at it for the test, and returns the socket's path. The test
  process is sent `{:editor_request, account}` for every request.
  """
  def start(test_pid \\ self()) do
    socket = Path.join(System.tmp_dir!(), "ed-#{System.unique_integer([:positive])}.sock")
    File.rm(socket)
    serve(socket, test_pid)
    ExUnit.Callbacks.on_exit(fn -> File.rm(socket) end)

    configure(socket)
    socket
  end

  defp serve(socket, test_pid) do
    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec(
        {Bandit, plug: {__MODULE__, test_pid}, ip: {:local, socket}, port: 0, startup_log: false},
        id: __MODULE__
      )
    )
  end

  @doc """
  Stops the stand-in, which closes every connection to it, and leaves its
  socket where it was, as an editor that will not stop does not, but one
  that is being restarted does for a moment.
  """
  def stop do
    ExUnit.Callbacks.stop_supervised!(__MODULE__)
  end

  @doc """
  Restarts the stand-in on `socket`, as a restart of the editor does:
  the connections to the old one are closed and the socket is a new file.
  The old file is kept until the new one is there, so the two can never
  be given the same inode.
  """
  def restart(socket, test_pid \\ self()) do
    if Process.whereis(__MODULE__) || supervised?(), do: stop()
    File.rename(socket, socket <> ".old")
    serve(socket, test_pid)
    File.rm(socket <> ".old")
    socket
  end

  defp supervised? do
    case ExUnit.fetch_test_supervisor() do
      {:ok, supervisor} ->
        Enum.any?(Supervisor.which_children(supervisor), &(elem(&1, 0) == __MODULE__))

      :error ->
        false
    end
  end

  @doc "Points `config :joseph, :editor` at `socket` (or nowhere, for `nil`) until the test ends."
  def configure(socket, more \\ []) do
    before = Application.get_env(:joseph, :editor)
    # The hold's copy would otherwise be beside the test database.
    copy = Path.join(System.tmp_dir!(), "ed-hold-copy")
    settings = Keyword.put_new([socket: socket] ++ more, :hold_copy, copy)
    Application.put_env(:joseph, :editor, settings)

    ExUnit.Callbacks.on_exit(fn ->
      # A test that logged a device out left the editor held shut.
      Joseph.Editor.Guard.reset()

      if before,
        do: Application.put_env(:joseph, :editor, before),
        else: Application.delete_env(:joseph, :editor)
    end)
  end

  @doc "Has the editor's page answer with `html` until the test ends."
  def page(html) do
    Application.put_env(:joseph, __MODULE__, html)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:joseph, __MODULE__) end)
  end

  @impl true
  def init(test_pid), do: test_pid

  @impl true
  def call(conn, test_pid) do
    {:ok, body, conn} = read_body(conn, length: 20_000_000)

    account = %{
      "method" => conn.method,
      "path" => conn.request_path,
      "query" => conn.query_string,
      "headers" => Map.new(conn.req_headers),
      "body" => body
    }

    send(test_pid, {:editor_request, account})

    cond do
      get_req_header(conn, "upgrade") != [] ->
        # A logout, or the editor being shut, while the editor is still
        # answering the upgrade.
        if conn.request_path in ["/vscode/held-handshake", "/vscode/logged-out-handshake"],
          do: log_out(conn.request_path)

        WebSockAdapter.upgrade(conn, Joseph.EditorUpstream.Echo, {account, test_pid}, [])

      page = conn.request_path == "/vscode/" && Application.get_env(:joseph, __MODULE__) ->
        conn |> put_resp_header("content-type", "text/html") |> send_resp(200, page)

      conn.request_path == "/vscode/set-cookie" ->
        conn
        |> prepend_resp_headers([
          {"set-cookie", "_joseph_key=stolen; path=/"},
          {"set-cookie", "vscode-theme=dark; path=/vscode"}
        ])
        |> send_resp(200, "cookies")

      conn.request_path == "/vscode/big" ->
        conn = send_chunked(conn, 200)

        Enum.reduce(1..64, conn, fn _, conn ->
          {:ok, conn} = chunk(conn, :binary.copy("x", 65_536))
          conn
        end)

      conn.request_path == "/vscode/no-content" ->
        send_resp(conn, 204, "")

      # Says more is coming and then goes away.
      conn.request_path == "/vscode/cut" ->
        conn = send_chunked(conn, 200)
        {:ok, _conn} = chunk(conn, "half")
        exit(:shutdown)

      # The editor is shut, as at a logout, or every device is logged out
      # with the editor left open, before any of the answer.
      conn.request_path in ["/vscode/held-first", "/vscode/logged-out-first"] ->
        log_out(conn.request_path)
        send_resp(conn, 200, "what the logged-out device asked for")

      # And between two pieces of it, once the first has gone through.
      conn.request_path in ["/vscode/held-midway", "/vscode/logged-out-midway"] ->
        conn = send_chunked(conn, 200)
        {:ok, conn} = chunk(conn, "before")
        Process.sleep(100)
        log_out(conn.request_path)
        {:ok, conn} = chunk(conn, "after")
        conn

      true ->
        conn
        |> put_resp_header("content-type", type(conn.request_path))
        |> cached(conn.request_path)
        |> put_resp_header("x-from-editor", "yes")
        |> put_resp_header("x-editor-hop", "1")
        |> put_resp_header("connection", "close, x-editor-hop")
        |> send_resp(200, Jason.encode!(account))
    end
  end

  defp log_out("/vscode/held-" <> _), do: Joseph.Editor.Guard.restart()

  defp log_out(_path),
    do: Joseph.Repo.update_all(Joseph.Auth.Device, set: [revoked_at: DateTime.utc_now()])

  defp type(path) do
    case Path.extname(path) do
      ".html" -> "text/html; charset=utf-8"
      ".svg" -> "image/svg+xml"
      ".js" -> "text/javascript"
      ".css" -> "text/css"
      ".woff2" -> "font/woff2"
      _ -> "application/json; charset=utf-8"
    end
  end

  defp cached(conn, path) do
    if String.contains?(path, "/static/"),
      do: put_resp_header(conn, "cache-control", "public, max-age=3600"),
      else: conn
  end
end
