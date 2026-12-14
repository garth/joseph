defmodule Joseph.EditorUpstream do
  @moduledoc """
  A stand-in for the editor in tests of `JosephWeb.EditorProxy`: a plug
  served on a Unix socket (`start/1`) that answers every request with a
  JSON account of what reached it, and takes a websocket upgrade with
  `Joseph.EditorUpstream.Echo`.

  A few paths answer otherwise, to try the proxy's handling of answers:
  `/vscode/set-cookie`, `/vscode/big`, `/vscode/no-content` and
  `/vscode/cut`.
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

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec(
        {Bandit, plug: {__MODULE__, test_pid}, ip: {:local, socket}, port: 0, startup_log: false},
        id: __MODULE__
      )
    )

    ExUnit.Callbacks.on_exit(fn -> File.rm(socket) end)

    configure(socket)
    socket
  end

  @doc "Points `config :joseph, :editor` at `socket` (or nowhere, for `nil`) until the test ends."
  def configure(socket) do
    before = Application.get_env(:joseph, :editor)
    Application.put_env(:joseph, :editor, socket: socket)

    ExUnit.Callbacks.on_exit(fn ->
      if before,
        do: Application.put_env(:joseph, :editor, before),
        else: Application.delete_env(:joseph, :editor)
    end)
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
        WebSockAdapter.upgrade(conn, Joseph.EditorUpstream.Echo, account, [])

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

      true ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("x-from-editor", "yes")
        |> put_resp_header("connection", "close")
        |> send_resp(200, Jason.encode!(account))
    end
  end
end
