defmodule JosephWeb.EditorProxy do
  @moduledoc """
  Serves the editor (`Joseph.Editor`) under `/vscode` to logged-in
  devices, by passing each request to the editor's Unix socket.

  The editor has no login of its own and its terminal is a shell as the
  server's user, so this plug is its only door, and a script that runs in
  this origin can open that terminal. The plug therefore refuses whatever
  it has no reason to pass. It is in the endpoint ahead of the request
  log, the parsers and the router: the body goes to the editor unread,
  and the hundreds of files a page loads are not logged one by one. In
  order, a request must pass:

    1. A path written plainly. Any `.`, `..`, empty, encoded slash or
       undecodable part is refused, so the editor never reads a path
       differently from this plug.
    2. The login. The session cookie is read with the endpoint's own
       session options and the device looked up as `require_device` does
       (`JosephWeb.Auth.fetch_device/2`). Without a device, a page
       request goes to `/login` and anything else, a websocket included,
       is answered 401 before any byte reaches the editor. The editor's
       page gives a browser whose cookie was set before the server had
       an HTTPS address the cookie again, for HTTPS alone, as a page of
       the app does (`JosephWeb.Auth.secure_cookie/2`), also when the
       page it gets says that the editor is restarting or that the
       folder is refused.
    3. Where the request comes from. A browser says so itself in
       `Sec-Fetch-Site`, which a page cannot set or change, and a request
       without the header is refused. Everything must be `same-origin`:
       started by a page of this app or of the editor. The one exception
       is the editor's page, which may also be opened with `none`: an
       address typed in, a bookmark, or a link followed from another
       program. Nothing another site starts is passed, whether it is a
       link, a pop-up, a frame, a form or a script. A websocket handshake
       need not carry the header, since Chromium sends none there, and is
       held to the origin rule instead; one that carries it twice is
       refused like any other request that does. The rule relies on the app's
       service worker (`priv/static/sw.js`) handling no fetches: one that
       did would make the requests itself.
    4. The origin, for a websocket and for any method that is not a read.
       The `Origin` header must be there and must be one of `origins/0`
       exactly, scheme, host and port (`JosephWeb.Origins`). This holds
       in development too, where the endpoint's `check_origin` is off.
    5. The document rule. A request the browser makes for a page or a
       frame (`Sec-Fetch-Dest`, `Sec-Fetch-Mode: navigate`) is passed for
       two addresses only. The editor's page opens at the top level and
       nowhere else. The page that hosts the editor's extension worker
       (`worker_host?/1`) opens only as a frame of this origin, with none
       of the parameters that would make it trust another origin
       (`parentOrigin`, `salt`): it runs a script that a message from its
       parent names. Every other file, the rest of the editor's package
       and its sign-in `callback` included, is refused as a page. A file
       from a workspace never loads as a page of this origin either.
    6. The editor being open. While it restarts after a logout
       (`Joseph.Editor.Guard`), every request that got this far is
       answered 503, and a request that was being passed on is cut
       (`JosephWeb.EditorProxy.Upstream`). The editor is shut before the
       device is revoked, so this covers a request that passed the login
       just before its device was logged out. The request's device is
       looked up again as well, when the request is sent and with each
       piece, and a request of a device that is logged out is answered
       401 or cut. A browser opening the page
       is told so by a page that asks again by itself, which is why this
       comes after the rules above: a request from another site is never
       answered with a page of this origin that then asks for the editor.
    7. The folder rule, for the editor's page: the address must name
       exactly one `folder`, a plain path that `Joseph.Editor.check_folder/1`
       allows, and beside it nothing but `vscode-coi`. VS Code reads the
       address in the browser, and takes the last of several, so the raw
       query is read here, not a parsed map. A `payload` is refused with
       every other parameter: it can name an extension to load and run
       from any folder.

  Of a request's headers the editor gets the few it reads and those
  that say what answer is wanted, and of its cookies only the editor's
  own (`JosephWeb.EditorProxy.Upstream.request_headers/1`). The session
  cookie, `Authorization`, `Referer`, `Forwarded`, `X-Original-Host` and
  every `X-Forwarded-*` header are not among them (the editor builds its
  page's addresses from `X-Forwarded-Prefix` and names its host in the
  page from the other two), and what comes back cannot set the session
  cookie. A request's body is
  passed on up to 100 MB and not a byte further.
  Every response says `nosniff`, `X-Frame-Options: SAMEORIGIN`,
  `Cross-Origin-Resource-Policy: same-origin` and `Referrer-Policy:
  no-referrer` (the address holds a path), and is `private` to the
  browser that asked. Every response also says `Content-Security-Policy:
  sandbox`, except the two pages above when they are opened as the
  document rule allows, and the files of the editor's package whose type
  cannot be a page (scripts, styles, fonts, pictures). So whatever the
  editor serves from the disk (`vscode-remote-resource`), fetches for an
  extension, or keeps as HTML in its package has no origin and runs no
  script if a browser ever shows it as a page.

  A websocket that is open when its device is revoked is closed
  (`JosephWeb.EditorProxy.Socket`), and the editor is restarted.

  The editor's `callback` page, which a sign-in at another site would
  send the browser back to, is not served as a page: such a return is a
  request another site starts, and the page hands the editor an address
  under a request number that counts up from one.

  One address below the editor's is answered here and never by the
  editor: that of the user's preferences
  (`JosephWeb.EditorProxy.Preferences`). It has to pass every rule above.

  Nothing here logs a query string or a header.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Joseph.Editor
  alias JosephWeb.EditorProxy.Preferences
  alias JosephWeb.EditorProxy.Socket
  alias JosephWeb.EditorProxy.Upstream

  @mount String.trim_leading(Editor.base_path(), "/")
  @reads ~w(GET HEAD OPTIONS)
  @documents ~w(document iframe frame embed object fencedframe)
  # The page in the editor's package that hosts its extension worker.
  @worker_host ~w(out vs workbench services extensions worker webWorkerExtensionHostIframe.html)
  # What the editor's page may be asked for with, and the worker's page.
  @page_keys ~w(folder vscode-coi)
  @worker_host_keys ~w(vscodeWebWorkerExtHostId debugged vscode-coi)
  @coi ["", "1", "2", "3"]

  @impl true
  def init(opts), do: %{cookie: Keyword.fetch!(opts, :cookie)}

  @impl true
  def call(%Plug.Conn{path_info: [@mount | rest]} = conn, opts) do
    conn |> handle(rest, opts) |> halt()
  end

  def call(conn, _opts), do: conn

  defp handle(conn, rest, opts) do
    with {:ok, socket} <- enabled(conn),
         :ok <- plain_path(conn),
         {:ok, conn, device} <- authenticate(conn, opts),
         {:ok, conn} <- allowed(conn, rest),
         conn = renew_cookie(conn),
         :ok <- open(conn),
         :ok <- page(conn, rest, device) do
      cond do
        upgrade?(conn) -> Socket.upgrade(conn, socket, device)
        Preferences.path?(rest) -> Preferences.call(conn)
        true -> Upstream.forward(conn, socket, opts.cookie)
      end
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

  defp authenticate(conn, _opts) do
    conn =
      conn
      |> JosephWeb.Endpoint.session([])
      |> fetch_session()
      |> JosephWeb.Auth.fetch_device([])

    case conn.assigns.current_device do
      nil -> {:refuse, logged_out(conn)}
      device -> {:ok, conn, device}
    end
  end

  # A browser can open the editor's page from a bookmark and never ask
  # for a page of the app, so the editor's page gives it its cookie for
  # HTTPS alone as those do (`JosephWeb.Auth.secure_cookie/2`), and
  # renews one that is getting old (`JosephWeb.Auth.renew_cookie/2`). It does
  # so as soon as the request is known to be a browser opening that page,
  # so the pages that say the editor is restarting, or that a folder is
  # not allowed, renew the cookie as well.
  defp renew_cookie(conn) do
    if conn.private[:editor_document] == :page,
      do: conn |> JosephWeb.Auth.secure_cookie([]) |> JosephWeb.Auth.renew_cookie([]),
      else: conn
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

  defp open(conn) do
    cond do
      not Editor.Guard.held?() ->
        :ok

      # A browser opening the page gets one that says so and asks again
      # by itself.
      conn.private[:editor_document] == :page ->
        {:refuse,
         conn
         |> put_resp_header("retry-after", "2")
         |> put_resp_header(editor_header(), "restarting")
         |> put_resp_header("refresh", "3")
         |> put_resp_header("cache-control", "private, no-store")
         |> JosephWeb.EditorHTML.refused(503, :restarting)}

      true ->
        {:refuse,
         conn
         |> put_resp_header("retry-after", "2")
         |> put_resp_header(editor_header(), "restarting")
         |> refuse(503, restarting())}
    end
  end

  @doc false
  def restarting,
    do: "The editor is restarting after a device was logged out. Try again shortly."

  @doc """
  The header on this server's own 502 and 503 for the editor (`restarting`
  or `not-answering`). The Android app tells them by it from a proxy's
  502 for a server that is down, and shows the page instead of its own
  "cannot be reached".
  """
  def editor_header, do: "x-joseph-editor"

  # Where the request comes from and what it is for: steps 3 to 5 of the
  # moduledoc.
  defp allowed(conn, rest) do
    cond do
      upgrade?(conn) -> websocket(conn)
      document?(conn) -> document(conn, rest)
      true -> resource(conn)
    end
  end

  defp websocket(conn) do
    with true <- site(conn) in [nil, "same-origin"] || :elsewhere,
         :ok <- origin(conn) do
      {:ok, conn}
    else
      :elsewhere -> {:refuse, elsewhere(conn)}
      refused -> refused
    end
  end

  defp resource(conn) do
    cond do
      site(conn) != "same-origin" -> {:refuse, elsewhere(conn)}
      conn.method in @reads -> {:ok, conn}
      true -> with :ok <- origin(conn), do: {:ok, conn}
    end
  end

  defp document(conn, rest) do
    site = site(conn)
    dest = get_req_header(conn, "sec-fetch-dest")
    navigate? = get_req_header(conn, "sec-fetch-mode") == ["navigate"]

    cond do
      rest == [] and site in ["same-origin", "none"] and dest == ["document"] and navigate? ->
        {:ok, put_private(conn, :editor_document, :page)}

      rest == [] ->
        # Asked for by another site, or as a frame.
        Logger.warning("Editor: refused its page to a request from elsewhere")
        {:refuse, JosephWeb.EditorHTML.refused(conn, 403, :elsewhere)}

      worker_host?(rest) and conn.method in ["GET", "HEAD"] and site == "same-origin" and
        dest == ["iframe"] and worker_host_query?(conn.query_string) ->
        {:ok, put_private(conn, :editor_document, :worker_host)}

      true ->
        {:refuse, refuse(conn, 403, "Only the editor's own page opens as a page.")}
    end
  end

  defp elsewhere(conn) do
    Logger.warning("Editor: refused a request that did not come from this app")
    refuse(conn, 403, "That request did not come from this app.")
  end

  # What the browser says of where the request was started: `nil` when it
  # does not say, and `:several` when the header is there more than once
  # or names more than one, which no browser sends and nothing is passed
  # for, a websocket included.
  defp site(conn) do
    case get_req_header(conn, "sec-fetch-site") do
      [] -> nil
      [site] -> if String.contains?(site, ","), do: :several, else: site
      _several -> :several
    end
  end

  defp origin(conn) do
    with [origin] <- get_req_header(conn, "origin"),
         true <- origin?(origin) do
      :ok
    else
      _ ->
        Logger.warning("Editor: refused a request from another origin")
        {:refuse, refuse(conn, 403, "That request did not come from this app.")}
    end
  end

  @doc """
  Whether `origin`, an `Origin` header, is one of `origins/0`: the same
  scheme, host and port, with nothing after them. The rule is
  `JosephWeb.Origins`', which the endpoint's own sockets are held to as
  well.
  """
  defdelegate origin?(origin), to: JosephWeb.Origins, as: :allowed?

  @doc "The origins the editor may be used from: `JosephWeb.Origins.list/1`."
  def origins, do: JosephWeb.Origins.list()
  def origins(listed), do: JosephWeb.Origins.list(listed)

  @doc """
  Whether a path below the editor's is a file of its package, which it
  serves under `static` or `<quality>-<commit>/static`, and so holds
  nothing from a workspace. The editor answers 404 under any other first
  part, and such a path is not taken for the package's here either.
  """
  def static?(["static" | _]), do: true
  def static?([version, "static" | _]), do: version?(version)
  def static?(_rest), do: false

  # The part of a path the editor puts before `static`: its quality
  # (`stable`, `insider`, or `oss` for a build with none) and its commit
  # (`dev` for a build with none), as `getServerProductRootPath` writes them.
  defp version?(part), do: part =~ ~r/\A[a-z]{1,20}-(?:[0-9a-f]{40}|dev)\z/

  @doc """
  Whether a path below the editor's is the page of its package that hosts
  the extension worker, the one file of the package besides the editor's
  page that opens as a document, and then only as a frame of this origin.
  """
  def worker_host?(["static" | @worker_host]), do: true
  def worker_host?([version, "static" | @worker_host]), do: version?(version)
  def worker_host?(_rest), do: false

  # The worker's page takes its parent's origin from `parentOrigin` when
  # it is given one, and then runs the script a message from that origin
  # names. The editor never gives it one on this server, so none is passed.
  defp worker_host_query?(query) do
    case pairs(query) do
      {:ok, pairs} ->
        Enum.all?(pairs, fn
          {"vscode-coi", value} -> value in @coi
          {key, _value} -> key in @worker_host_keys
        end)

      :error ->
        false
    end
  end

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
  for exactly one `folder` that is a plain path, with nothing beside it
  but `vscode-coi`, and otherwise `{:error, reason}` with `:no_folder`,
  `:several_folders`, `:other_window` (a `workspace` file or an empty
  window is asked for), `:other_parameter` (anything else, a `payload`
  included) or `:invalid_path`.
  """
  def folder(query) when is_binary(query) do
    case pairs(query) do
      :error ->
        {:error, :invalid_path}

      {:ok, pairs} ->
        keys = Enum.map(pairs, &elem(&1, 0))

        cond do
          Enum.any?(keys, &(&1 in ["workspace", "ew"])) ->
            {:error, :other_window}

          Enum.any?(pairs, fn {key, value} ->
            key not in @page_keys or (key == "vscode-coi" and value not in @coi)
          end) ->
            {:error, :other_parameter}

          true ->
            case for {"folder", value} <- pairs, do: value do
              [] -> {:error, :no_folder}
              ["/" <> _ = folder] -> {:ok, folder}
              [_other] -> {:error, :invalid_path}
              _several -> {:error, :several_folders}
            end
        end
    end
  end

  # The names and values of a query string, or `:error` when one of them
  # cannot be decoded.
  defp pairs(query) do
    pairs =
      for pair <- String.split(query, "&", trim: true) do
        case String.split(pair, "=", parts: 2) do
          [key, value] -> {decode(key), decode(value)}
          [key] -> {decode(key), ""}
        end
      end

    if Enum.any?(pairs, fn {key, value} -> key == nil or value == nil end),
      do: :error,
      else: {:ok, pairs}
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
    |> put_resp_header("cache-control", "private, no-store")
    |> send_resp(status, message)
  end
end
