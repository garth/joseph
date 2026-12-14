defmodule JosephWeb.EditorProxy do
  @moduledoc """
  Serves the editor (`Joseph.Editor`) under `/vscode` to logged-in
  devices, by passing each request to the editor's Unix socket.

  The editor has no login of its own and its terminal is a shell as the
  server's user, so this plug is its only door. It is in the endpoint
  ahead of the request log, the parsers and the router: the body goes to
  the editor unread, and the hundreds of files a page loads are not
  logged one by one. In order, a request must pass:

    1. A path written plainly. Any `.`, `..`, empty, encoded slash or
       undecodable part is refused, so the editor never reads a path
       differently from this plug.
    2. The login. The session cookie is read with the endpoint's own
       session options and the device looked up as `require_device` does
       (`JosephWeb.Auth.fetch_device/2`). Without a device, a page
       request goes to `/login` and anything else, a websocket included,
       is answered 401 before any byte reaches the editor.
    3. The origin, for a websocket and for any method that is not a read.
       The `Origin` header must be there and must pass the endpoint's
       `check_origin`, as LiveView's own socket requires. The session
       cookie is `SameSite=Lax`, which a browser does not send on a
       websocket or a POST from another site, so this is the second check
       of the same thing.
    4. The document rule. A request the browser makes for a page or a
       frame (`Sec-Fetch-Dest`, `Sec-Fetch-Mode: navigate`) is passed only
       for the editor's own page, its sign-in callback and the files of
       the editor's package (`static`, where it keeps a frame of its own).
       A file from a workspace never loads as a page of this origin,
       where its scripts would act as the logged-in user.
    5. The folder rule, for the editor's page: the address must name
       exactly one `folder`, a plain path that `Joseph.Editor.check_folder/1`
       allows, and no `workspace` or `ew`. VS Code reads the folder from
       the address in the browser, and takes the last of several, so the
       raw query is read here, not a parsed map.

  What goes to the editor has the session cookie taken out of it, and
  what comes back cannot set that cookie. Every response says `nosniff`,
  `X-Frame-Options: SAMEORIGIN`, `Cross-Origin-Resource-Policy:
  same-origin` and `Referrer-Policy: no-referrer` (the address holds a
  path). Every response that is not
  one of the editor's own pages or package files, so anything it serves
  from the disk (`vscode-remote-resource`) or fetches for an extension,
  also says `Content-Security-Policy: sandbox`, for a browser that sends
  no `Sec-Fetch` headers: shown as a page, it has no origin and runs no
  script.

  A websocket that is open when its device is revoked is closed
  (`JosephWeb.EditorProxy.Socket`).

  Nothing here logs a query string or a header.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Joseph.Editor
  alias JosephWeb.EditorProxy.Socket
  alias JosephWeb.EditorProxy.Upstream

  @mount String.trim_leading(Editor.base_path(), "/")
  @reads ~w(GET HEAD OPTIONS)
  @documents ~w(document iframe frame embed object fencedframe)
  # The pages of the editor's own that a browser may open as a page.
  @pages [[], ["callback"]]

  @impl true
  def init(opts) do
    session = Keyword.fetch!(opts, :session)
    %{session: Plug.Session.init(session), cookie: Keyword.fetch!(session, :key)}
  end

  @impl true
  def call(%Plug.Conn{path_info: [@mount | rest]} = conn, opts) do
    conn |> handle(rest, opts) |> halt()
  end

  def call(conn, _opts), do: conn

  defp handle(conn, rest, opts) do
    with {:ok, socket} <- enabled(conn),
         :ok <- plain_path(conn),
         {:ok, conn, device} <- authenticate(conn, opts),
         :ok <- origin(conn),
         :ok <- document(conn, rest),
         :ok <- page(conn, rest, device) do
      if upgrade?(conn),
        do: Socket.upgrade(conn, socket, opts.cookie, device),
        else: Upstream.forward(conn, socket, opts.cookie)
    else
      {:refuse, conn} -> conn
    end
  end

  defp enabled(conn) do
    case Editor.socket() do
      nil -> {:refuse, refuse(conn, 404, "The editor is not set up on this server.")}
      socket -> {:ok, socket}
    end
  end

  defp plain_path(conn) do
    decoded =
      Enum.map(conn.path_info, fn part ->
        try do
          URI.decode(part)
        rescue
          ArgumentError -> nil
        end
      end)

    plain? =
      not (conn.request_path =~ ~r/%(?![0-9A-Fa-f]{2})/) and
        Enum.all?(decoded, fn part ->
          is_binary(part) and String.valid?(part) and part not in ["", ".", ".."] and
            not String.contains?(part, ["/", "\\", <<0>>])
        end)

    written = "/" <> Enum.join(conn.path_info, "/")

    if plain? and conn.request_path in [written, written <> "/"],
      do: :ok,
      else: {:refuse, refuse(conn, 400, "That is not an address of the editor.")}
  end

  defp authenticate(conn, opts) do
    conn =
      conn
      |> Plug.Session.call(opts.session)
      |> fetch_session()
      |> JosephWeb.Auth.fetch_device([])

    case conn.assigns.current_device do
      nil -> {:refuse, logged_out(conn)}
      device -> {:ok, conn, device}
    end
  end

  # A browser opening the page is sent to log in. Everything else gets a
  # plain 401: a script or a websocket can do nothing with a login page.
  defp logged_out(conn) do
    if conn.method == "GET" and not upgrade?(conn) and navigation?(conn) do
      conn
      |> put_resp_header("location", "/login")
      |> refuse(302, "Log in to Joseph first.")
    else
      refuse(conn, 401, "Log in to Joseph first.")
    end
  end

  defp origin(conn) do
    if upgrade?(conn) or conn.method not in @reads do
      with [_origin] <- get_req_header(conn, "origin"),
           %Plug.Conn{halted: false} <-
             Phoenix.Socket.Transport.check_origin(conn, __MODULE__, JosephWeb.Endpoint, [], & &1) do
        :ok
      else
        _ ->
          Logger.warning("Editor: refused a request from another origin")
          {:refuse, refuse(conn, 403, "That request did not come from this app.")}
      end
    else
      :ok
    end
  end

  defp document(conn, rest) do
    if document?(conn) and not upgrade?(conn) and not own?(rest),
      do: {:refuse, refuse(conn, 403, "Only the editor's own page opens as a page.")},
      else: :ok
  end

  @doc """
  Whether a path below the editor's is one of its own pages or a file of
  its package, which it serves under `static` or `<quality>-<commit>/static`,
  and so holds nothing from a workspace.
  """
  def own?(rest) when rest in @pages, do: true
  def own?(["static" | _]), do: true
  def own?([_version, "static" | _]), do: true
  def own?(_rest), do: false

  # The editor's page. Its websocket has the same path, and is not a page.
  defp page(conn, [], device) do
    cond do
      upgrade?(conn) ->
        :ok

      conn.method not in ["GET", "HEAD"] ->
        {:refuse, refuse(conn, 405, "The editor's page can only be read.")}

      conn.request_path == "/" <> @mount ->
        # Without the slash the page's own addresses would not be under it.
        {:refuse,
         conn
         |> put_resp_header("location", "/" <> @mount <> "/" <> query(conn))
         |> refuse(302, "")}

      true ->
        with {:ok, folder} <- folder(conn.query_string),
             {:ok, folder} <- Editor.check_folder(folder) do
          Logger.info("Editor: device #{device.id} opened #{inspect(folder)}")
          :ok
        else
          {:error, reason} ->
            Logger.warning("Editor: refused a folder (#{reason}) for device #{device.id}")
            {:refuse, JosephWeb.EditorHTML.refused(conn, 403, reason)}
        end
    end
  end

  defp page(_conn, _rest, _device), do: :ok

  defp query(%Plug.Conn{query_string: ""}), do: ""
  defp query(%Plug.Conn{query_string: query}), do: "?" <> query

  @doc """
  The one folder a query string names, read as the editor's page reads
  it (`URLSearchParams`, where the last of several wins): `{:ok, folder}`
  for exactly one `folder` that is a plain path, and otherwise
  `{:error, reason}` with `:no_folder`, `:several_folders`,
  `:other_window` (a `workspace` file or an empty window is asked for)
  or `:invalid_path`.
  """
  def folder(query) when is_binary(query) do
    pairs =
      for pair <- String.split(query, "&", trim: true) do
        case String.split(pair, "=", parts: 2) do
          [key, value] -> {decode(key), decode(value)}
          [key] -> {decode(key), ""}
        end
      end

    keys = Enum.map(pairs, &elem(&1, 0))

    cond do
      Enum.any?(pairs, fn {key, value} -> key == nil or value == nil end) ->
        {:error, :invalid_path}

      Enum.any?(keys, &(&1 in ["workspace", "ew"])) ->
        {:error, :other_window}

      true ->
        case for {"folder", value} <- pairs, do: value do
          [] -> {:error, :no_folder}
          ["/" <> _ = folder] -> {:ok, folder}
          [_other] -> {:error, :invalid_path}
          _several -> {:error, :several_folders}
        end
    end
  end

  defp decode(text) do
    URI.decode_www_form(text)
  rescue
    ArgumentError -> nil
  end

  @doc false
  def upgrade?(conn) do
    conn
    |> get_req_header("upgrade")
    |> Enum.any?(&(String.downcase(&1) == "websocket"))
  end

  defp navigation?(conn) do
    case get_req_header(conn, "sec-fetch-mode") do
      [mode | _] -> mode == "navigate"
      [] -> conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/html"))
    end
  end

  defp document?(conn) do
    get_req_header(conn, "sec-fetch-mode") == ["navigate"] or
      Enum.any?(get_req_header(conn, "sec-fetch-dest"), &(&1 in @documents))
  end

  @doc false
  def refuse(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> send_resp(status, message)
  end
end
