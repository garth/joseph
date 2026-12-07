defmodule Joseph.MCP do
  @moduledoc """
  The MCP interface: a JSON-RPC server on a Unix socket, reached by agents
  through the `joseph mcp` stdio bridge.

  A connection acts as one session. The bridge presents a token on its
  first line, the token names the session, and the session's kind decides
  which tools the caller sees. The server issues tokens when it launches an
  agent, so a worker cannot present itself as the coordinator.
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @salt "mcp session"

  @doc "The socket path from configuration, or `nil` when the listener is disabled."
  def socket_path do
    Application.get_env(:joseph, __MODULE__, [])[:socket] || nil
  end

  @doc "Issues the token that lets an agent connect as `session_id`."
  def token(session_id) when is_binary(session_id) do
    Phoenix.Token.sign(secret(), @salt, session_id)
  end

  @doc "Returns the session a token was issued for."
  def authenticate(token) when is_binary(token) do
    with {:ok, session_id} <- Phoenix.Token.verify(secret(), @salt, token, max_age: :infinity),
         %Session{} = session <- Sessions.get_session(session_id) do
      {:ok, session}
    else
      _ -> {:error, :unauthorised}
    end
  end

  def authenticate(_token), do: {:error, :unauthorised}

  @doc "The role a session has as an MCP caller."
  def role(%Session{kind: "coordinator"}), do: :coordinator
  def role(%Session{kind: "worker"}), do: :worker
  def role(%Session{kind: "long-running"}), do: :ops

  defp secret do
    Application.fetch_env!(:joseph, JosephWeb.Endpoint)[:secret_key_base]
  end
end
