defmodule Joseph.MCP.Protocol do
  @moduledoc """
  The MCP protocol layer: JSON-RPC 2.0 messages, one JSON object per line.

  `handle_line/2` takes one line from a client and the session it is acting
  as (`nil` if it has not presented a valid token) and returns the line to
  send back, or `nil` when the message needs no answer.

  Only tools are served. Resources and subscriptions are not implemented.
  """

  alias Joseph.MCP.Tools
  alias Joseph.Sessions.Session

  @versions ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05)
  @default_version "2025-06-18"

  @parse_error -32_700
  @invalid_request -32_600
  @method_not_found -32_601
  @invalid_params -32_602
  @unauthorised -32_001
  @no_decision -32_002

  @spec handle_line(String.t(), Session.t() | nil) :: iodata() | nil
  def handle_line(line, caller) do
    case Jason.decode(line) do
      {:ok, %{"jsonrpc" => "2.0", "method" => method, "id" => id} = message}
      when is_binary(method) and (is_binary(id) or is_integer(id)) ->
        params = Map.get(message, "params", %{})
        method |> request(params, caller) |> encode(id)

      # Notifications and responses from the client need no answer.
      {:ok, %{"jsonrpc" => "2.0", "method" => method}} when is_binary(method) ->
        nil

      {:ok, %{"jsonrpc" => "2.0", "id" => _} = message}
      when is_map_key(message, "result") or is_map_key(message, "error") ->
        nil

      {:ok, _other} ->
        encode({:error, @invalid_request, "Invalid request"}, nil)

      {:error, _} ->
        encode({:error, @parse_error, "Parse error"}, nil)
    end
  end

  defp request("ping", _params, _caller), do: {:ok, %{}}

  # `joseph login`, which carries no session token. Whoever can open the
  # socket is the user the server runs as, on the server's own machine,
  # and that is what a login link stands for. An agent's session may not
  # ask for one.
  defp request("joseph/login", params, nil) do
    base = if is_map(params) and is_binary(params["base"]), do: params["base"]
    link = Joseph.Auth.create_login_link(base)
    {:ok, %{url: link.url, code: link.code, expires_at: link.expires_at}}
  end

  # `joseph phone adb-address` and `adb-connect`, which carry no session
  # token either. That keeps an agent's own connection from asking, and
  # no more than that: any process of the server's user, a task's agent
  # among them, can run the command, which opens the socket with no
  # token. The address is no secret from that user, who could read it
  # from the database, and asking costs the phone little, since the
  # server asks a phone at most once in a few seconds and one caller at
  # a time (`Joseph.Phone.Adb.current/1`).
  defp request("joseph/phone_adb", _params, nil) do
    case Joseph.Phone.Adb.current() do
      {:ok, info} ->
        {:ok,
         info |> adb_info() |> Map.put(:target, Joseph.Phone.Adb.target(info)) |> adb_program()}

      {:error, :no_phone} ->
        {:ok, %{error: "no_phone"}}

      {:error, {:no_adb, info}} ->
        {:ok, info |> adb_info() |> Map.put(:error, "no_adb")}
    end
  end

  defp request(_method, _params, nil) do
    {:error, @unauthorised,
     "Not authorised. The bridge must be started with a valid JOSEPH_MCP_TOKEN."}
  end

  defp request("initialize", params, _caller) when is_map(params) do
    requested = params["protocolVersion"]

    {:ok,
     %{
       protocolVersion: if(requested in @versions, do: requested, else: @default_version),
       # The bridge sends the notification after it has connected again,
       # since the server may have come back as another version.
       capabilities: %{tools: %{listChanged: true}},
       serverInfo: %{name: "joseph", version: to_string(Application.spec(:joseph, :vsn))}
     }}
  end

  defp request("tools/list", _params, caller), do: {:ok, %{tools: Tools.list(caller)}}

  # Sent by `joseph signal` from harness hooks. It is not a tool, so agents
  # are not offered it.
  defp request("joseph/signal", %{"event" => event} = params, caller) when is_binary(event) do
    case Joseph.Sessions.signal(caller.id, event, params["data"]) do
      :ok -> {:ok, %{}}
      {:error, reason} -> {:error, @invalid_params, "Signal refused: #{inspect(reason)}"}
    end
  end

  # Sent by `joseph permission` from a harness's permission hook. The answer
  # comes when someone decides, which can be a long time later.
  defp request("joseph/permission", params, caller) when is_map(params) do
    request = Map.take(params, ~w(tool_name tool_input permission_suggestions screen))

    case Joseph.Sessions.request_permission(caller.id, request) do
      {:ok, decision} -> {:ok, decision}
      {:error, reason} -> {:error, @no_decision, "No decision: #{inspect(reason)}"}
    end
  end

  defp request("tools/call", %{"name" => name} = params, caller) when is_binary(name) do
    case Tools.call(caller, name, Map.get(params, "arguments") || %{}) do
      {:ok, result} ->
        {:ok, tool_result(result, false)}

      {:error, message} ->
        {:ok, tool_result(%{error: message}, true)}

      :unknown_tool ->
        {:error, @invalid_params, "Unknown tool: #{name}"}
    end
  end

  defp request("tools/call", _params, _caller) do
    {:error, @invalid_params, "tools/call needs a tool name"}
  end

  defp request(method, _params, _caller) do
    {:error, @method_not_found, "Method not found: #{method}"}
  end

  defp tool_result(result, error?) do
    %{
      content: [%{type: "text", text: Jason.encode!(result)}],
      structuredContent: result,
      isError: error?
    }
  end

  defp encode({:ok, result}, id) do
    [Jason.encode_to_iodata!(%{jsonrpc: "2.0", id: id, result: result}), ?\n]
  end

  defp encode({:error, code, message}, id) do
    [
      Jason.encode_to_iodata!(%{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}),
      ?\n
    ]
  end

  # The adb program the operator named (`JOSEPH_ADB`), for the command to
  # run. The command cannot read the setting itself where an agent runs
  # it: an agent's shell is not given the server's settings
  # (`Joseph.ServerEnv`).
  defp adb_program(answer) do
    case Application.get_env(:joseph, :phone, [])[:adb] do
      program when is_binary(program) and program != "" -> Map.put(answer, :adb, program)
      _ -> answer
    end
  end

  defp adb_info(info) do
    %{
      address: info.address,
      port: info.port,
      kind: info.kind,
      at: info.at,
      fresh: info.fresh,
      connected: info.connected,
      device: info.device,
      node: info.node
    }
  end
end
