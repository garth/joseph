defmodule Joseph.Harness.Permission do
  @moduledoc """
  The client side of `joseph permission`: passes a harness's permission
  prompt to the server and waits for the decision.

  Claude Code runs it as its `PermissionRequest` hook, with a description
  of the tool call on standard input. The request travels over the MCP
  socket as a `joseph/permission` request, like a signal does.
  """

  alias Joseph.Harness.Signal

  @doc """
  Asks the server to decide the tool call that `input` describes. Returns
  the decision, a map with `"behavior"` (`"allow"` or `"deny"`) and, for a
  refusal, `"message"`. Takes the same options as the bridge.
  """
  def request(input, opts \\ []) when is_map(input) do
    Signal.request("joseph/permission", input, opts)
  end

  @doc "What a Claude Code `PermissionRequest` hook prints for `decision`."
  def hook_output(decision) do
    %{
      hookSpecificOutput: %{
        hookEventName: "PermissionRequest",
        decision: Map.take(decision, ["behavior", "message"])
      }
    }
  end
end
