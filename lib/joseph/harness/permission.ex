defmodule Joseph.Harness.Permission do
  @moduledoc """
  The client side of `joseph permission`: passes a harness's permission
  prompt to the server and waits for the decision.

  Claude Code runs it as its `PermissionRequest` hook, with a description
  of the tool call on standard input. GitHub Copilot runs it as its
  `notification` hook (`joseph permission copilot`), and a notification
  that it waits at a permission prompt is sent as a request with
  `"screen" => true`. The request travels over the MCP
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

  @doc """
  The request for a GitHub Copilot notification that it waits at a
  permission prompt: its title as the tool, its message (such as "Path
  permission needed: /etc/hostname") as the input, and `"screen" => true`,
  which tells the server to answer the prompt on the screen. The folder
  Copilot works in goes along as `"cwd"` when the notification names it,
  under that name or as `"workingDirectory"`.
  """
  def copilot_request(%{} = notification) do
    folder = notification["cwd"] || notification["workingDirectory"]
    folder = if is_binary(folder), do: %{"cwd" => folder}, else: %{}

    Map.merge(folder, %{
      "tool_name" => notification["title"] || "Permission needed",
      "tool_input" => %{"message" => notification["message"]},
      "screen" => true
    })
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
