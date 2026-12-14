defmodule JosephWeb.EditorProxy.Upstream do
  @moduledoc """
  The HTTP leg of `JosephWeb.EditorProxy`: one request to the editor's
  Unix socket over a connection of its own, with the body streamed both
  ways, and the headers both legs of the proxy send and take.
  """

  import Plug.Conn

  require Logger

  # Headers that belong to one connection and are never passed on.
  @hop ~w(connection keep-alive proxy-authenticate proxy-authorization proxy-connection
          te trailer transfer-encoding upgrade expect)
  # The body goes to the editor in chunks as it is read, so its length is
  # never restated from a header the browser wrote.
  @framing ~w(content-length)
  @connect_timeout 5_000
  @receive_timeout 120_000
  @chunk 1_000_000
  # More than the editor ever posts; its file transfers use the websocket.
  @max_body 100_000_000

  @doc "Passes the request to the editor and its answer back."
  def forward(conn, socket, cookie) do
    with {:ok, mint} <- connect(socket),
         {:ok, mint, ref, conn} <- request(mint, conn, cookie) do
      respond(conn, mint, ref, cookie)
    else
      {:error, :too_large, conn} ->
        JosephWeb.EditorProxy.refuse(
          conn,
          413,
          "That is more than the editor takes in one request."
        )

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
  The request headers to pass on: everything but the headers of the
  connection itself and the session cookie named `cookie`, which the
  editor has no use for and must not see.
  """
  def request_headers(conn, cookie) do
    named = connection_named(conn.req_headers)

    for {name, value} <- conn.req_headers,
        name not in @hop and name not in @framing and name not in named,
        value = if(name == "cookie", do: without_cookie(value, cookie), else: value),
        value != "",
        do: {name, value}
  end

  defp connection_named(headers) do
    for {"connection", value} <- headers,
        name <- Plug.Conn.Utils.list(value),
        do: String.downcase(name)
  end

  defp without_cookie(value, cookie) do
    value
    |> String.split(";")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or cookie_name(&1) == cookie))
    |> Enum.join("; ")
  end

  defp cookie_name(pair), do: pair |> String.split("=", parts: 2) |> hd() |> String.trim()

  defp request(mint, conn, cookie) do
    headers = request_headers(conn, cookie)

    if body?(conn) do
      with {:ok, mint, ref} <-
             Mint.HTTP.request(mint, conn.method, target(conn), headers, :stream) do
        send_body(mint, ref, conn, 0)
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

  defp send_body(mint, _ref, conn, sent) when sent > @max_body do
    Mint.HTTP.close(mint)
    {:error, :too_large, conn}
  end

  defp send_body(mint, ref, conn, sent) do
    case read_body(conn, length: @chunk, read_length: @chunk) do
      {:ok, data, conn} ->
        with {:ok, mint} <- Mint.HTTP.stream_request_body(mint, ref, data),
             {:ok, mint} <- Mint.HTTP.stream_request_body(mint, ref, :eof) do
          {:ok, mint, ref, conn}
        else
          {:error, mint, reason} -> closed(mint, reason, conn)
        end

      {:more, data, conn} ->
        case Mint.HTTP.stream_request_body(mint, ref, data) do
          {:ok, mint} -> send_body(mint, ref, conn, sent + byte_size(data))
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
  # `{status, headers}` until the response has begun, then `:streaming`
  # or `:sent`.
  defp respond(conn, mint, ref, cookie, state \\ {nil, nil}) do
    case Mint.HTTP.recv(mint, 0, @receive_timeout) do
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

  defp step({:status, ref, status}, {conn, {_status, headers}}, ref, _cookie),
    do: {:cont, {conn, {status, headers}}}

  # An interim answer (100, 103) is not the response.
  defp step({:headers, ref, _headers}, {conn, {status, _}}, ref, _cookie) when status < 200,
    do: {:cont, {conn, {nil, nil}}}

  defp step({:headers, ref, headers}, {conn, {status, _}}, ref, cookie) do
    conn = %{conn | resp_headers: response_headers(headers, conn, cookie)}

    if conn.method == "HEAD" or status in [204, 304] do
      {:cont, {send_resp(conn, status, ""), :sent}}
    else
      {:cont, {send_chunked(conn, status), :streaming}}
    end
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

  # Before the response began, the browser can be told. After that the
  # connection is dropped, so that a file cut short is not taken, and
  # cached, as a whole one.
  defp cut_off(conn, {_status, _headers}, reason), do: unavailable(conn, reason)

  defp cut_off(_conn, _state, reason) do
    raise JosephWeb.EditorProxy.Error, "the editor's answer stopped part way: #{inspect(reason)}"
  end

  defp unavailable(conn, reason) do
    Logger.warning("Editor: no answer from the editor (#{inspect(reason)})")
    JosephWeb.EditorProxy.refuse(conn, 502, "The editor is not answering. Try again shortly.")
  end

  @doc """
  The response headers to pass back: the editor's, without the headers of
  its connection, its length (the body is sent in chunks) and any cookie
  that would replace the session's, and with this proxy's own.
  """
  def response_headers(headers, conn, cookie) do
    passed =
      for {name, value} <- headers,
          name = String.downcase(name),
          name not in @hop and name != "content-length",
          not (name == "set-cookie" and cookie_name(value) == cookie),
          do: {name, value}

    own = [
      {"x-content-type-options", "nosniff"},
      {"x-frame-options", "SAMEORIGIN"},
      {"cross-origin-resource-policy", "same-origin"},
      {"referrer-policy", "no-referrer"}
    ]

    # Anything but the editor's own pages and package files may hold what
    # a workspace or an extension wrote: inert if a browser ever shows it
    # as a page.
    own =
      if JosephWeb.EditorProxy.own?(tl(conn.path_info)),
        do: own,
        else: [{"content-security-policy", "sandbox"} | own]

    names = Enum.map(own, &elem(&1, 0))
    Enum.reject(passed, fn {name, _} -> name in names end) ++ own
  end
end
