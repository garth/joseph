defmodule Joseph.MCP do
  @moduledoc """
  The MCP interface: a JSON-RPC server on a Unix socket, reached by agents
  through the `joseph mcp` stdio bridge.

  A connection acts as one session. The bridge presents a token on its
  first line, the token names the session, and the session's kind decides
  which tools the caller sees. The server issues tokens when it launches an
  agent, so a worker cannot present itself as Joseph.

  A token works for as long as its session. It stops when the session is
  archived, or ten minutes after it completed, failed or was cancelled.
  In those minutes an agent whose reply was lost can repeat the call that
  finished its task, and the harness's hook can report the end of the
  turn (`Joseph.MCP.Tools.call/3` refuses everything else). After them the
  token of a session that is not archived does one thing: a hook's word
  that the turn has ended stops the session's own agent, since a last turn
  can go on for longer than that (`Joseph.MCP.Protocol`). The signature
  has no date of its own: the session's row decides, and it is read when
  a bridge connects and again on every request.
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @salt "mcp session"

  # Seconds that a token outlives its session's end.
  @grace 10 * 60

  @doc "The socket path from configuration, or `nil` when the listener is disabled."
  def socket_path do
    Application.get_env(:joseph, __MODULE__, [])[:socket] || nil
  end

  @doc """
  The path of the tasks' socket, or `nil` when the listener is disabled.

  It is the one socket a task in the sandbox (`Joseph.Sandbox`) can
  reach, and it is in a folder of its own beside the main socket, so that
  the folder can be mounted there with nothing else in it. It serves only
  a session that runs in the sandbox, with its token: a caller with no
  token, which the main socket takes for the `joseph` command of the
  server's own user, is refused here.
  """
  def tasks_socket_path do
    config = Application.get_env(:joseph, __MODULE__, [])

    cond do
      config[:tasks_socket] -> config[:tasks_socket]
      socket = config[:socket] -> Path.join([Path.dirname(socket), "tasks", "mcp.sock"])
      true -> nil
    end
  end

  @doc "Issues the token that lets an agent connect as `session_id`."
  def token(session_id) when is_binary(session_id) do
    Phoenix.Token.sign(secret(), @salt, session_id)
  end

  @doc """
  Returns the session a token was issued for or, when the token no longer
  works, `{:error, {:ended, session_id}}` for a session that has closed,
  `{:error, :ended}` for one that is archived and `{:error,
  :unauthorised}` for a token that was never good.
  """
  def authenticate(token) when is_binary(token) do
    case Phoenix.Token.verify(secret(), @salt, token, max_age: :infinity) do
      {:ok, session_id} -> session_id |> Sessions.get_session() |> in_time()
      _ -> {:error, :unauthorised}
    end
  end

  def authenticate(_token), do: {:error, :unauthorised}

  @doc """
  Whether a connection may still act as `session`, which it presented the
  token of earlier: `:ok`, `{:error, {:ended, session_id}}` or `{:error,
  :ended}`, as for `authenticate/1`.
  """
  def check(%Session{id: id}) do
    case id |> Sessions.get_session() |> in_time() do
      {:ok, _session} -> :ok
      {:error, {:ended, _id}} = ended -> ended
      {:error, _reason} -> {:error, :ended}
    end
  end

  defp in_time(nil), do: {:error, :unauthorised}
  defp in_time(%Session{status: "archived"}), do: {:error, :ended}

  defp in_time(%Session{ended_at: ended_at} = session) do
    cond do
      not Session.closed?(session) -> {:ok, session}
      ended_at && DateTime.diff(DateTime.utc_now(), ended_at) < @grace -> {:ok, session}
      true -> {:error, {:ended, session.id}}
    end
  end

  @doc "The role a session has as an MCP caller."
  def role(%Session{kind: "coordinator"}), do: :coordinator
  def role(%Session{kind: "worker"}), do: :worker
  def role(%Session{kind: "long-running"}), do: :ops

  defp secret do
    Application.fetch_env!(:joseph, JosephWeb.Endpoint)[:secret_key_base]
  end
end
