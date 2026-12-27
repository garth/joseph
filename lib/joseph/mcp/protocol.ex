defmodule Joseph.MCP.Protocol do
  @moduledoc """
  The MCP protocol layer: JSON-RPC 2.0 messages, one JSON object per line.

  `serve/3` takes one line from a client, the caller and a function that
  sends the answer. The caller is the session the client acts as, `nil` for
  one that presented no token, `:refused` for one whose token is not valid,
  or, for one whose token has stopped working (`Joseph.MCP.authenticate/1`),
  `{:ended, session_id}` while its session is not archived and `:ended`
  once it is. It is `:unchecked` while the token cannot be checked, which
  is answered so that the client knows nothing was done. A session's token
  is checked again on each request, since the session can end while its
  bridge stays connected.

  A `complete_task` refused for messages the agent may not have read is
  answered with the messages. They count as read once that answer has been
  sent (`Joseph.Sessions.refusal_sent/3`), so if it could not be, a repeat
  of the call gets them again.

  A request that raises or waits too long is answered with an error, and
  what is logged of it is the kind of failure and the place
  (`Joseph.Failure`), without the request.

  Only tools are served. Resources and subscriptions are not implemented.
  """

  require Logger

  alias Joseph.Failure
  alias Joseph.Harness.Permission
  alias Joseph.MCP
  alias Joseph.MCP.Tools
  alias Joseph.Sessions.Session

  @versions ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05)
  @default_version "2025-06-18"

  @parse_error -32_700
  @invalid_request -32_600
  @method_not_found -32_601
  @invalid_params -32_602
  @internal_error -32_603
  @unauthorised -32_001
  @no_decision -32_002
  # -32_003 is the bridge's own, for a server it cannot reach.
  @not_checked -32_004

  @doc """
  The code of the error that says a session's token could not be checked,
  so that nothing was done and the same request can be made again.
  """
  def not_checked, do: @not_checked

  @type caller :: Session.t() | nil | :refused | :unchecked | :ended | {:ended, String.t()}

  @doc """
  Handles one line and gives the answer, if the message needs one, to
  `send`, which returns `:ok` or `{:error, reason}`.
  """
  @spec serve(String.t(), caller(), (iodata() -> :ok | {:error, term()})) :: :ok
  def serve(line, caller, send) do
    {reply, shown} = handle(line, caller)
    if reply != nil and send.(reply) == :ok and shown != nil, do: shown(caller, shown)
    :ok
  end

  @doc "The answer to one line, or `nil` when the message needs none."
  @spec handle_line(String.t(), caller()) :: iodata() | nil
  def handle_line(line, caller), do: line |> handle(caller) |> elem(0)

  # The answer that showed the agent the messages has gone. If this cannot
  # be written down, the next `complete_task` shows them again.
  defp shown(%Session{} = session, seqs) do
    Joseph.Sessions.refusal_sent(session.id, seqs, %{sender: "session/" <> session.id})
  catch
    kind, reason ->
      Logger.warning(
        "Messages shown to #{session.id} could not be marked as read: " <>
          Failure.describe(kind, reason, __STACKTRACE__)
      )
  end

  # The answer, and the numbers of the messages in it that the agent has
  # not been shown before, if any.
  defp handle(line, caller) do
    case Jason.decode(line) do
      {:ok, %{"jsonrpc" => "2.0", "method" => method, "id" => id} = message}
      when is_binary(method) and (is_binary(id) or is_integer(id)) ->
        params = Map.get(message, "params", %{})
        answer(method, params, caller, id)

      # Notifications and responses from the client need no answer.
      {:ok, %{"jsonrpc" => "2.0", "method" => method}} when is_binary(method) ->
        {nil, nil}

      {:ok, %{"jsonrpc" => "2.0", "id" => _} = message}
      when is_map_key(message, "result") or is_map_key(message, "error") ->
        {nil, nil}

      {:ok, _other} ->
        {encode({:error, @invalid_request, "Invalid request"}, nil), nil}

      {:error, _} ->
        {encode({:error, @parse_error, "Parse error"}, nil), nil}
    end
  end

  # The token is checked before anything is done, so when the check itself
  # fails the answer can say that nothing was.
  defp answer(method, params, caller, id) do
    {result, shown} =
      case current(caller) do
        {:ok, caller} -> attempt(method, params, caller)
        :unchecked -> {unchecked(method), nil}
      end

    {encode(result, id), shown}
  end

  defp attempt(method, params, caller) do
    case request(method, params, caller) do
      {:shows, result, seqs} -> {result, seqs}
      result -> {result, nil}
    end
  catch
    kind, reason ->
      Logger.error("An MCP request failed: " <> Failure.describe(kind, reason, __STACKTRACE__))
      {failed(method, Failure.timeout?(kind, reason)), nil}
  end

  defp current(%Session{} = session) do
    case MCP.check(session) do
      :ok -> {:ok, session}
      {:error, ended} -> {:ok, ended}
    end
  catch
    kind, reason ->
      Logger.error(
        "An MCP request was refused, as its token could not be checked: " <>
          Failure.describe(kind, reason, __STACKTRACE__)
      )

      :unchecked
  end

  defp current(:unchecked), do: :unchecked
  defp current(caller), do: {:ok, caller}

  @unchecked "The server could not check this session's token just now, so this call was " <>
               "not made and nothing has changed. Make the same call again."

  defp unchecked("tools/call"), do: {:ok, tool_result(%{error: @unchecked}, true)}
  defp unchecked(_method), do: {:error, @not_checked, @unchecked}

  defp failed("tools/call", slow?) do
    text = failure(slow?) <> " A repeated complete_task or fail_task does no harm."
    {:ok, tool_result(%{error: text}, true)}
  end

  defp failed(_method, slow?), do: {:error, @internal_error, failure(slow?)}

  defp failure(slow?) do
    what = if slow?, do: "The server took too long to answer", else: "The server failed"

    what <> ", so it is not known whether this took effect. Check before you repeat it."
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

  # The last turn of a task can go on long after `complete_task`, and its
  # end is what stops the agent, whenever it comes. Nothing the hook says
  # beside that is passed on.
  defp request("joseph/signal", %{"event" => event}, {:ended, id})
       when event in ["turn_ended", "turn_failed"] do
    Joseph.Sessions.last_turn_ended(id)
    {:ok, %{}}
  end

  defp request(method, params, {:ended, _id}), do: request(method, params, :ended)

  # The harness of an agent left open goes on running its hooks after the
  # session is over. They are answered as if the session had declined, and
  # nothing is recorded, so that they show no error in its terminal.
  defp request("joseph/signal", _params, :ended), do: {:ok, %{}}

  defp request("joseph/permission", _params, :ended),
    do: {:error, @no_decision, "No decision: this session has ended"}

  defp request(_method, _params, :ended) do
    {:error, @unauthorised, "This session has ended, so its token no longer works."}
  end

  defp request(_method, _params, caller) when caller in [nil, :refused] do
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

  # What a permission request keeps of what the hook sent. `cwd` is the
  # folder the call runs in. `tool_use_id` is Claude
  # Code's name for the call, which it gives again once the call is made.
  # The five before it are OpenCode's, and say how the command shown came
  # about (`priv/opencode/plugin.js`).
  @permission_fields ~w(tool_name tool_input permission_suggestions screen cwd
                        partial whole requested requested_cwd evaluated tool_use_id)

  # Sent by `joseph permission` from a harness's permission hook. The answer
  # comes when someone decides, which can be a long time later.
  #
  # A tool of a connector in the policy comes here on every call, because
  # the harness was given a gate for the whole server (`joseph permission
  # gate`). One on the connector's `read` list is allowed at once and
  # nobody is asked. Any other is put to the person under the connector's
  # label, and when nobody decides, or the task has ended, it is refused
  # in words the agent reads. So is a tool that goes by a connector's name
  # while its server is another one or is not known, a tool on the `read`
  # list included, and the person is told so in place of the label. A call
  # that gets no answer at all, because the server went away, is refused by
  # the gate itself.
  defp request("joseph/permission", params, caller) when is_map(params) do
    request = Map.take(params, @permission_fields)
    event = params["hook_event_name"]
    planning? = params["permission_mode"] == "plan" and event == "PreToolUse"

    case Joseph.Policy.connector(request["tool_name"], params["mcp_server"]) do
      {:read, _connector} ->
        {:ok, %{behavior: "allow"}}

      # Claude Code makes no such call in plan mode, whatever a hook allows,
      # so nobody is asked about one.
      _ when planning? ->
        {:ok, %{behavior: "deny", message: Permission.planning()}}

      {kind, connector} ->
        label = if kind == :change, do: connector.label
        request = Map.merge(request, about(kind, connector, event))

        case Joseph.Sessions.request_permission(caller.id, request) do
          {:ok, decision} ->
            {:ok, decision}

          {:error, _reason} ->
            {:ok, %{behavior: "deny", message: Permission.unanswered(label)}}
        end

      nil ->
        case Joseph.Sessions.request_permission(caller.id, request) do
          {:ok, decision} -> {:ok, decision}
          {:error, reason} -> {:error, @no_decision, "No decision: #{inspect(reason)}"}
        end
    end
  end

  # Sent by `joseph permission sent`, which Claude Code runs after a call to
  # a connector's tool.
  defp request("joseph/permission_sent", params, caller) when is_map(params) do
    Joseph.Tasks.SentCheck.run(caller, params)
    {:ok, %{}}
  end

  defp request("tools/call", %{"name" => name} = params, caller) when is_binary(name) do
    case Tools.call(caller, name, Map.get(params, "arguments") || %{}) do
      {:ok, result} ->
        {:ok, tool_result(result, false)}

      {:error, message} ->
        {:ok, tool_result(%{error: message}, true)}

      {:unread_input, message, seqs} ->
        {:shows, {:ok, tool_result(%{error: message}, true)}, seqs}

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

  # What the server adds to a request about a connector's tool. The rules
  # in Claude Code's own settings are asked after the gate, so a request that
  # comes from there (`PermissionRequest`) can be the second for one call.
  defp about(kind, connector, event) do
    about =
      if kind == :change,
        do: %{"connector" => connector.label, "connector_server" => connector.server},
        else: %{"connector_unsure" => true}

    if event == "PermissionRequest", do: Map.put(about, "own_rule", true), else: about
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
