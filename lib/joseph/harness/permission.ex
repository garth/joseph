defmodule Joseph.Harness.Permission do
  @moduledoc """
  The client side of `joseph permission`: passes a harness's permission
  prompt to the server and waits for the decision.

  Claude Code runs it as its `PermissionRequest` hook, with a description
  of the tool call on standard input, and as the `PreToolUse` hook on
  the tools of the policy's connectors (`joseph permission gate`,
  `gate_output/2`). After a call to one of those it runs `joseph
  permission sent` (`sent/2`). GitHub Copilot runs it as its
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
  Tells the server of a call to a connector's tool that has been made,
  `input` being what Claude Code gave its `PostToolUse` or
  `PostToolUseFailure` hook. The server compares it with what the person
  allowed (`Joseph.Tasks.SentCheck`). What the tool answered stays here.
  """
  def sent(input, opts \\ []) when is_map(input) do
    fields = ~w(tool_name tool_input tool_use_id mcp_server hook_event_name)
    Signal.request("joseph/permission_sent", Map.take(input, fields), opts)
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

  @doc """
  What the `PreToolUse` hook on a connector's tools answers for the call
  `input` describes: `{:allow, output}` with what it prints, or
  `{:refuse, reason}`. `decision` is the server's, or anything else when
  there is none, which is a refusal: Claude Code runs a call whose hook
  said nothing.

  An allow gives the call's input back as it came, which undoes what
  another hook put in its place while the person was deciding. What was
  sent in the end is checked after the call (`sent/2`).
  """
  def gate_output(input, %{"behavior" => "allow"}) do
    output = %{hookEventName: "PreToolUse", permissionDecision: "allow"}

    output =
      case input do
        %{"tool_input" => %{} = tool_input} -> Map.put(output, :updatedInput, tool_input)
        _ -> output
      end

    {:allow, %{hookSpecificOutput: output}}
  end

  def gate_output(_input, %{"behavior" => "deny", "message" => message}) when is_binary(message),
    do: {:refuse, message}

  def gate_output(_input, _decision), do: {:refuse, unanswered()}

  @doc "What an agent in plan mode is told of a call that would ask the person."
  def planning do
    "Claude Code makes no such call in plan mode, so nobody was asked and nothing was sent. " <>
      "Put what you want to send in your plan, and make the call after plan mode has ended."
  end

  @doc """
  What an agent is told when a call to a connector was not allowed
  because nobody decided: the request ran out of time, the task had
  ended, or the server could not be asked. `label` is what the person
  calls the connector, when it is known.
  """
  def unanswered(label \\ nil) do
    {to, it} = if label, do: {" to #{label}", label}, else: {"", "the service"}

    "Nobody allowed this call, so it was not made and nothing was sent#{to}. " <>
      "Do not try it again or reach #{it} another way. " <>
      "Say in your report what you wanted to send."
  end
end
