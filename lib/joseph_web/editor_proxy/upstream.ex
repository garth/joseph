defmodule JosephWeb.EditorProxy.Upstream do
  @moduledoc """
  The HTTP leg of `JosephWeb.EditorProxy`: one request to the editor's
  Unix socket over a connection of its own, with the body streamed both
  ways, and the headers both legs of the proxy send and take. The one
  answer that is read whole is the editor's page, which gets a script
  added when preferences are kept on the server
  (`JosephWeb.EditorProxy.Preferences.page/1`).
  """

  import Plug.Conn

  require Logger

  alias JosephWeb.EditorProxy.Preferences

  # Headers that belong to one connection and are never passed on.
  @hop ~w(connection keep-alive proxy-authenticate proxy-authorization proxy-connection
          te trailer transfer-encoding upgrade expect)
  # The request headers the editor is shown: those its server reads
  # (openvscode-server 1.109.5: `Host`, `Cookie`, `Origin`,
  # `Accept-Language`, `If-None-Match` and the four `X-` ones its page
  # sends for an extension's files) and those that say what answer is
  # wanted. Every other header stays here: a credential the browser holds
  # for this origin, the address of the page the browser came from, a
  # header the app's own pages add, and what a proxy in front of this
  # server said of the request (`Forwarded`, `X-Original-Host` and every
  # `X-Forwarded-*`). The editor builds the addresses in its page from
  # `X-Forwarded-Prefix` and names its own host in the page from
  # `X-Original-Host` or `X-Forwarded-Host`. It is served under one fixed
  # path here, and the host it is told is the one the request was made to.
  # The body goes on in chunks, so its length is never restated either.
  @passed ~w(accept accept-encoding accept-language content-type cookie host if-modified-since
             if-none-match origin range x-client-commit x-client-name x-client-version
             x-machine-id)
  # The cookies the editor is shown, by their whole names: the one its
  # server reads. openvscode-server 1.109.5 reads its page's language
  # from this cookie, and a connection token from `vscode-tkn`, which the
  # editor is started without. Its page reads its other cookies in the
  # browser. A name that only begins like one of the editor's can be
  # another program's, set for the whole host.
  @cookies ~w(vscode.nls.locale)
  # The types of a file of the editor's package that a browser never shows
  # as a page with scripts of its own. Anything else it serves is
  # sandboxed, whatever the request said it was for.
  @inert ~w(text/javascript application/javascript text/css application/json
            application/manifest+json application/wasm application/octet-stream text/plain
            application/font-woff application/font-woff2 application/x-font-ttf
            application/vnd.ms-fontobject)
  @inert_kinds ~w(font audio video)
  @images ~w(image/png image/jpeg image/gif image/webp image/avif image/bmp image/x-icon
             image/vnd.microsoft.icon)
  @connect_timeout 5_000
  @receive_timeout 120_000
  @chunk 1_000_000
  # More than the editor ever posts; its file transfers use the websocket.
  # `config :joseph, :editor, max_body:` sets another limit, which the
  # tests do.
  @max_body 100_000_000

  @doc """
  Passes the request to the editor and its answer back.

  The editor may be shut while this runs (`Joseph.Editor.Guard`), for a
  device logged out after the proxy's own checks. The hold is looked at
  again, and the request's own device looked up again, before the
  request is sent, with each piece of its body and with each piece of
  the answer. Once the editor is shut or the device logged out, nothing
  more is passed either way: the request is answered 503 or 401 if
  nothing has been sent back yet, and the connection is dropped if
  something has.

  A body is passed on piece by piece up to the limit and no further: the
  piece that would take it past the limit is not sent, the connection to
  the editor is closed with the request unfinished, and the answer is 413.
  """
  def forward(conn, socket, cookie) do
    with {:ok, mint} <- connect(socket),
         {:ok, mint} <- still_open(mint, conn),
         {:ok, mint, ref, conn} <- request(mint, conn) do
      respond(conn, mint, ref, cookie)
    else
      {:error, :too_large, conn} ->
        JosephWeb.EditorProxy.refuse(
          conn,
          413,
          "That is more than the editor takes in one request."
        )

      {:error, reason, conn} when reason in [:held, :logged_out] ->
        stopped(conn, reason)

      {:error, reason} when reason in [:held, :logged_out] ->
        stopped(conn, reason)

      {:error, reason, conn} ->
        unavailable(conn, reason)

      {:error, reason} ->
        unavailable(conn, reason)
    end
  end

  @doc "A connection to the editor's socket, in passive mode."
  def connect(socket) do
    Mint.HTTP.connect(:http, {:local, socket}, 0,
      mode: :passive,
      protocols: [:http1],
      hostname: "localhost",
      timeout: @connect_timeout
    )
  end

  @doc "The path and query to ask the editor for, as the browser sent them."
  def target(%Plug.Conn{request_path: path, query_string: ""}), do: path
  def target(%Plug.Conn{request_path: path, query_string: query}), do: path <> "?" <> query

  @doc """
  The request headers to pass on: the few the editor has a use for
  (`@passed`), less any its `Connection` header names, and of the
  cookies only those the editor's server reads, by their whole names
  (`@cookies`). The session cookie and every other cookie of this origin
  stay here.
  """
  def request_headers(conn) do
    named = connection_named(conn.req_headers)

    for {name, value} <- conn.req_headers,
        name in @passed and name not in named,
        value = if(name == "cookie", do: own_cookies(value), else: value),
        value != "",
        do: {name, value}
  end

  @doc """
  Why nothing more of this request may pass, if that is so: since the
  proxy let it through, the editor was shut (`:held`) or its device
  logged out (`:logged_out`). `nil` when it may.
  """
  def stop(conn) do
    device = conn.assigns[:current_device]

    cond do
      Joseph.Editor.Guard.held?() -> :held
      not Joseph.Auth.active_device?(device && device.id) -> :logged_out
      true -> nil
    end
  end

  defp still_open(mint, conn) do
    if reason = stop(conn) do
      Mint.HTTP.close(mint)
      {:error, reason}
    else
      {:ok, mint}
    end
  end

  defp stopped(conn, :held) do
    conn
    |> put_resp_header("retry-after", "2")
    |> put_resp_header(JosephWeb.EditorProxy.editor_header(), "restarting")
    |> JosephWeb.EditorProxy.refuse(503, JosephWeb.EditorProxy.restarting())
  end

  defp stopped(conn, :logged_out),
    do: JosephWeb.EditorProxy.refuse(conn, 401, "Log in to Joseph first.")

  defp connection_named(headers) do
    for {"connection", value} <- headers,
        name <- Plug.Conn.Utils.list(value),
        do: String.downcase(name)
  end

  defp own_cookies(value) do
    value
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(cookie_name(&1) in @cookies))
    |> Enum.join("; ")
  end

  defp cookie_name(pair), do: pair |> String.split("=", parts: 2) |> hd() |> String.trim()

  defp request(mint, conn) do
    headers = request_headers(conn)
    # A page that is to be changed has to come as plain text.
    headers = if(page?(conn), do: List.keydelete(headers, "accept-encoding", 0), else: headers)

    if body?(conn) do
      with {:ok, mint, ref} <-
             Mint.HTTP.request(mint, conn.method, target(conn), headers, :stream) do
        send_body(mint, ref, conn, max_body())
      else
        {:error, mint, reason} -> closed(mint, reason)
      end
    else
      case Mint.HTTP.request(mint, conn.method, target(conn), headers, nil) do
        {:ok, mint, ref} -> {:ok, mint, ref, conn}
        {:error, mint, reason} -> closed(mint, reason)
      end
    end
  end

  # A request that can carry a body has it passed on, whether or not it
  # says how long it is (HTTP/2 need not).
  defp body?(conn) do
    conn.method not in ["GET", "HEAD", "OPTIONS"] or
      get_req_header(conn, "transfer-encoding") != [] or
      get_req_header(conn, "content-length") not in [[], ["0"]]
  end

  defp max_body, do: Application.get_env(:joseph, :editor, [])[:max_body] || @max_body

  # Each piece is counted before it is sent, the last one too, so the
  # editor is never given more than the limit. `room` is what is left
  # of it.
  defp send_body(mint, ref, conn, room) do
    case read_body(conn, length: @chunk, read_length: @chunk) do
      {more, data, conn} when more in [:ok, :more] and byte_size(data) > room ->
        Mint.HTTP.close(mint)
        {:error, :too_large, conn}

      {:ok, data, conn} ->
        with {:ok, mint} <- still_open(mint, conn),
             {:ok, mint} <- Mint.HTTP.stream_request_body(mint, ref, data),
             {:ok, mint} <- Mint.HTTP.stream_request_body(mint, ref, :eof) do
          {:ok, mint, ref, conn}
        else
          {:error, reason} -> {:error, reason, conn}
          {:error, mint, reason} -> closed(mint, reason, conn)
        end

      {:more, data, conn} ->
        with {:ok, mint} <- still_open(mint, conn),
             {:ok, mint} <- Mint.HTTP.stream_request_body(mint, ref, data) do
          send_body(mint, ref, conn, room - byte_size(data))
        else
          {:error, reason} -> {:error, reason, conn}
          {:error, mint, reason} -> closed(mint, reason, conn)
        end

      {:error, reason} ->
        closed(mint, reason, conn)
    end
  end

  defp closed(mint, reason) do
    Mint.HTTP.close(mint)
    {:error, reason}
  end

  defp closed(mint, reason, conn) do
    Mint.HTTP.close(mint)
    {:error, reason, conn}
  end

  # Reads the editor's answer and sends it on as it comes. `state` is
  # `{status, headers}` until the response has begun (with the page so far
  # beside the headers, when it is one to change), then `:streaming` or
  # `:sent`.
  defp respond(conn, mint, ref, cookie, state \\ {nil, nil}) do
    case recv(mint, conn) do
      {:ok, mint, responses} ->
        case Enum.reduce_while(responses, {conn, state}, &step(&1, &2, ref, cookie)) do
          {:done, conn} ->
            Mint.HTTP.close(mint)
            conn

          {:error, conn, state, reason} ->
            Mint.HTTP.close(mint)
            cut_off(conn, state, reason)

          {conn, state} ->
            respond(conn, mint, ref, cookie, state)
        end

      {:error, mint, reason, _responses} ->
        Mint.HTTP.close(mint)
        cut_off(conn, state, reason)
    end
  end

  # What the editor sent is passed on only while the editor is open and
  # the device logged in: what arrives after that is dropped with the
  # connection.
  defp recv(mint, conn) do
    with {:ok, mint, responses} <- Mint.HTTP.recv(mint, 0, @receive_timeout) do
      if reason = stop(conn),
        do: {:error, mint, reason, []},
        else: {:ok, mint, responses}
    end
  end

  defp step({:status, ref, status}, {conn, {_status, headers}}, ref, _cookie),
    do: {:cont, {conn, {status, headers}}}

  # An interim answer (100, 103) is not the response.
  defp step({:headers, ref, _headers}, {conn, {status, _}}, ref, _cookie) when status < 200,
    do: {:cont, {conn, {nil, nil}}}

  defp step({:headers, ref, headers}, {conn, {status, _}}, ref, cookie) do
    headers = response_headers(headers, conn, cookie)

    cond do
      conn.method == "HEAD" or status in [204, 304] ->
        {:cont, {send_resp(%{conn | resp_headers: headers}, status, ""), :sent}}

      status == 200 and page?(conn) ->
        {:cont, {conn, {status, {:page, headers, []}}}}

      true ->
        {:cont, {send_chunked(%{conn | resp_headers: headers}, status), :streaming}}
    end
  end

  defp step({:data, ref, data}, {conn, {status, {:page, headers, read}}}, ref, _cookie),
    do: {:cont, {conn, {status, {:page, headers, [read | data]}}}}

  defp step({:done, ref}, {conn, {status, {:page, headers, read}}}, ref, _cookie) do
    page = read |> IO.iodata_to_binary() |> Preferences.page()
    {:halt, {:done, send_resp(%{conn | resp_headers: headers}, status, page)}}
  end

  defp step({:data, ref, data}, {conn, :streaming}, ref, _cookie) do
    case chunk(conn, data) do
      {:ok, conn} -> {:cont, {conn, :streaming}}
      # The browser went away: nothing is left to tell.
      {:error, _reason} -> {:halt, {:done, conn}}
    end
  end

  defp step({:data, ref, _data}, acc, ref, _cookie), do: {:cont, acc}
  defp step({:done, ref}, {conn, _state}, ref, _cookie), do: {:halt, {:done, conn}}

  defp step({:error, ref, reason}, {conn, state}, ref, _cookie),
    do: {:halt, {:error, conn, state, reason}}

  defp step(_other, acc, _ref, _cookie), do: {:cont, acc}

  # The editor's page, when a script is to be put on it.
  defp page?(conn),
    do: conn.private[:editor_document] == :page and Joseph.Editor.Preferences.enabled?()

  # Before the response began, the browser can be told. After that the
  # connection is dropped, so that a file cut short is not taken, and
  # cached, as a whole one.
  defp cut_off(conn, {_status, _headers}, reason) when reason in [:held, :logged_out],
    do: stopped(conn, reason)

  defp cut_off(conn, {_status, _headers}, reason), do: unavailable(conn, reason)

  defp cut_off(_conn, _state, reason) do
    raise JosephWeb.EditorProxy.Error, "the editor's answer stopped part way: #{inspect(reason)}"
  end

  defp unavailable(conn, reason) do
    Logger.warning("Editor: no answer from the editor (#{Joseph.Failure.name(reason)})")
    conn = put_resp_header(conn, JosephWeb.EditorProxy.editor_header(), "not-answering")

    # A browser opening the editor's page is told so on a page.
    if conn.private[:editor_document] == :page,
      do: JosephWeb.EditorHTML.refused(conn, 502, :not_answering),
      else:
        JosephWeb.EditorProxy.refuse(conn, 502, "The editor is not answering. Try again shortly.")
  end

  @doc """
  The response headers to pass back: the editor's, without the headers of
  its connection (those its `Connection` header names included), its
  length (the body is sent in chunks) and any cookie that would replace
  the session's, and with this proxy's own, which take the place of the
  editor's of the same name. One of them tells nginx not to buffer the
  answer, so that an answer cut off here stops at the browser too.

  Every answer is `private` to the browser that asked. A file of the
  editor's package keeps the editor's caching otherwise, and anything
  else, which may hold what is in a workspace, is not stored at all.

  Every answer is sandboxed (`Content-Security-Policy: sandbox`) except
  the editor's two pages when they are opened as the document rule
  allows (`conn.private.editor_document`), and the files of its package
  whose type cannot be a page. So an HTML or SVG file in the package, and
  whatever a workspace or an extension wrote, is inert if a browser ever
  shows it as a page.
  """
  def response_headers(headers, conn, cookie) do
    headers = for {name, value} <- headers, do: {String.downcase(name), value}
    named = connection_named(headers)
    rest = tl(conn.path_info)

    passed =
      for {name, value} <- headers,
          name not in @hop and name != "content-length" and name not in named,
          not (name == "set-cookie" and cookie_name(value) == cookie),
          do: {name, value}

    package? = JosephWeb.EditorProxy.static?(rest)
    document? = conn.private[:editor_document] != nil

    own = [
      {"x-content-type-options", "nosniff"},
      {"x-frame-options", "SAMEORIGIN"},
      {"cross-origin-resource-policy", "same-origin"},
      {"referrer-policy", "no-referrer"},
      # As on the router's pages, which the proxy's answers never reach.
      {"permissions-policy", "camera=()"},
      # nginx would otherwise read an answer to its end and go on handing
      # it to the browser after a logout had cut it off here, as with a
      # file the app sends (`JosephWeb.SendFile`).
      {"x-accel-buffering", "no"},
      {"cache-control", cache_control(passed, package? and not document?)}
    ]

    own =
      if document? or (package? and inert?(passed)),
        do: own,
        else: [{"content-security-policy", "sandbox"} | own]

    # With `no-store`, an older way of saying how long to keep it has no
    # place either.
    names = ["expires", "pragma" | Enum.map(own, &elem(&1, 0))]
    Enum.reject(passed, fn {name, _} -> name in names end) ++ own
  end

  # A file of the package is the same for everyone and holds no secret,
  # so the editor's own caching stands, kept to this browser. Everything
  # else is not kept.
  defp cache_control(headers, true) do
    directives =
      for {"cache-control", value} <- headers,
          directive <- String.split(value, ","),
          directive = String.trim(directive),
          directive != "" and String.downcase(directive) not in ["public", "private"],
          do: directive

    case directives do
      [] -> "private, no-cache"
      directives -> Enum.join(["private" | directives], ", ")
    end
  end

  defp cache_control(_headers, false), do: "private, no-store"

  defp inert?(headers) do
    case for {"content-type", value} <- headers, do: value do
      [value] ->
        type = value |> String.split(";") |> hd() |> String.trim() |> String.downcase()

        type in @inert or type in @images or
          Enum.any?(@inert_kinds, &String.starts_with?(type, &1 <> "/"))

      _ ->
        false
    end
  end
end
