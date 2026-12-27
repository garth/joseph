defmodule Joseph.Tasks.SentCheck do
  @moduledoc """
  Compares a call that a task's agent has made to a connector's tool with
  what the person allowed.

  The gate (`joseph permission gate`) asks before a call, and it is Claude
  Code that makes the call, with its own settings and other hooks. So the
  server does not take it for granted that what it allowed is what was
  sent. The check comes after the call and cannot take it back.

  Claude Code runs `joseph permission sent` when the call is over, with
  the input the tool was given and the call's id. A call that is not among
  the allowed requests of the session with that id and that input is
  written to the log as an `unapproved_call` event and reported upstream,
  so that Joseph tells the user. The event and the report name the tool and
  say what is wrong, and hold nothing of what was sent.
  """

  import Ecto.Query

  alias Joseph.{Policy, Repo, Sessions, Tasks}
  alias Joseph.Sessions.{Event, Session}

  @doc """
  Checks the call `params` describes, made by `session`'s agent. Returns
  `:ok` for one that may have been made, or the kind of fault: `:changed`,
  `:refused` or `:not_asked`.
  """
  def run(%Session{} = session, %{} = params) do
    connector = Policy.connector(params["tool_name"], params["mcp_server"])

    case connector do
      {:read, _connector} ->
        :ok

      _ ->
        with fault when fault != :ok <- fault(session, params), do: tell(session, params, fault)
    end
  end

  defp fault(session, params) do
    case request(session, params["tool_use_id"]) do
      nil ->
        :not_asked

      %Event{payload: payload} = request ->
        cond do
          not allowed?(session, request) -> :refused
          payload["tool_name"] != params["tool_name"] -> :changed
          (payload["tool_input"] || %{}) != (params["tool_input"] || %{}) -> :changed
          true -> :ok
        end
    end
  end

  # The newest request for the call, since a call can be asked about twice.
  defp request(session, id) when is_binary(id) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session.id and e.type == "permission_requested" and
            fragment("json_extract(?, '$.tool_use_id')", e.payload) == ^id,
        order_by: [desc: e.seq],
        limit: 1
    )
  end

  defp request(_session, _id), do: nil

  defp allowed?(session, request) do
    Repo.exists?(
      from e in Event,
        where:
          e.session_id == ^session.id and e.type == "permission_answered" and
            e.seq > ^request.seq and
            fragment("json_extract(?, '$.request')", e.payload) == ^request.seq and
            fragment("json_extract(?, '$.behavior')", e.payload) == "allow"
    )
  end

  defp tell(session, params, fault) do
    payload = %{
      tool: params["tool_name"],
      fault: to_string(fault),
      # The tool answered with an error, so it may have done nothing.
      failed: params["hook_event_name"] == "PostToolUseFailure"
    }

    with {:ok, event} <-
           Sessions.append_event(session.id, %{type: "unapproved_call", payload: payload}) do
      Tasks.report_unapproved(session, payload, event.seq)
    end

    fault
  end
end
