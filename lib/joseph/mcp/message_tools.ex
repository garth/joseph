defmodule Joseph.MCP.MessageTools do
  @moduledoc """
  The tools for messages between linked tasks (`Joseph.Messages`): a
  worker's `send_message` and `list_peers`, and Joseph's `link_tasks`,
  `unlink_tasks`, `resume_chain` and `end_chain`. `Joseph.MCP.Tools` lists
  them with the others and passes their calls here. `start_task`'s
  `peers` and `peer_purpose` are in `Joseph.MCP.Tools`, with the rest of
  `start_task`.
  """

  alias Joseph.Messages
  alias Joseph.Sessions.Session

  @task_id %{type: "string", description: "A task's ID, as start_task or list_tasks gives it."}

  @pause %{
    type: "integer",
    description:
      "Which pause you decide on, as the chain_paused report or the user's message gives it. " <>
        "The call is refused when the chain has paused again since, and when you leave this " <>
        "out for a chain that has paused more than once."
  }

  @definitions [
    %{
      name: "send_message",
      roles: [:worker],
      description:
        "Send a message to a task Joseph has linked yours to (list_peers lists them). " <>
          "The peer gets it as a message from the server, inside a joseph-message " <>
          "envelope that names your task. Use it for what the link is for, as Joseph " <>
          "worded its purpose. The body is masked for secrets, and control characters " <>
          "and escape sequences are taken out of it; at most " <>
          "#{Messages.max_chars()} characters. Never put a secret, a token or a " <>
          "password in a message. Give reply_to to answer a message (its id, such as " <>
          "m_12, from the envelope). Set expects_reply when you will wait for the " <>
          "answer: if your turn then ends with no reporting tool, your task waits for " <>
          "the reply, which starts your next turn, and Joseph is told if none comes. " <>
          "The result's state is queued, sent or delivered, or held, with held saying " <>
          "why: open_question (the peer waits for an answer to its own question and gets " <>
          "your message after that) or chain_paused (the exchange reached a limit and " <>
          "Joseph decides whether it goes on; carry on with what you can do alone).",
      inputSchema: %{
        type: "object",
        properties: %{
          to: %{
            type: "string",
            description: "The peer's task ID, or its name where only one peer has it."
          },
          body: %{type: "string", description: "The message."},
          reply_to: %{
            type: "string",
            description: "The id of the message this answers, such as m_12."
          },
          expects_reply: %{
            type: "boolean",
            description: "true when you will wait for the peer's answer."
          },
          key: %{
            type: "string",
            description:
              "An idempotency key of your own. A repeat with the same key gets the first " <>
                "answer back and sends nothing."
          }
        },
        required: ["to", "body"]
      }
    },
    %{
      name: "list_peers",
      roles: [:worker],
      description:
        "List the tasks Joseph has linked yours to, which you can send messages: each " <>
          "one's ID, name, status and workspace, what the link is for, and its chains " <>
          "of messages, with their status (active, paused or ended) and how many hops " <>
          "each has had.",
      inputSchema: %{type: "object", properties: %{}}
    },
    %{
      name: "link_tasks",
      roles: [:coordinator],
      description:
        "Link two open tasks so that each can send the other messages, for the purpose " <>
          "you give, until either closes or you unlink them. Use it for tasks already " <>
          "running; for a new task, give start_task peers. Each task is told who its " <>
          "peer is, where it works and what the link is for. Word the purpose narrowly, " <>
          "above all when one task reads outside content (a scratch, named or none " <>
          "workspace) and the other can push. Two tasks on different repositories are " <>
          "linked only while links.across_repositories is on in AGENTS.md, and only when " <>
          "the user's request spans both projects; the purpose then names both. A task " <>
          "has a limited number of links (limits.peers_per_task).",
      inputSchema: %{
        type: "object",
        properties: %{
          a: @task_id,
          b: @task_id,
          purpose: %{
            type: "string",
            description:
              "What the tasks may message each other about, in a few words, such as " <>
                "review of PR 240."
          }
        },
        required: ["a", "b", "purpose"]
      }
    },
    %{
      name: "unlink_tasks",
      roles: [:coordinator],
      description:
        "End the link between two tasks, and every chain of messages over it. Messages " <>
          "held in a paused chain are not delivered. Both tasks are told.",
      inputSchema: %{
        type: "object",
        properties: %{a: @task_id, b: @task_id},
        required: ["a", "b"]
      }
    },
    %{
      name: "resume_chain",
      roles: [:coordinator],
      description:
        "Let a chain of messages that a limit paused go on (a chain_paused report names " <>
          "it). The limit that tripped is raised for that chain by extend, in the " <>
          "limit's own unit (hops, messages or minutes for the wall time), or by the " <>
          "limit's own figure when extend is left out, and the held messages are " <>
          "delivered in order, each checked against the limits again: one that breaks a " <>
          "limit pauses its chain again, and the result's paused names it. Resume one " <>
          "that a loop paused (loop: true) only when the user has said so.",
      inputSchema: %{
        type: "object",
        properties: %{
          chain: %{type: "string", description: "The chain's id, such as c_7."},
          extend: %{
            type: "integer",
            description: "How much to raise the limit that tripped, in its own unit."
          },
          pause: @pause
        },
        required: ["chain"]
      }
    },
    %{
      name: "end_chain",
      roles: [:coordinator],
      description:
        "End a chain of messages: the messages held in it are not delivered, both tasks " <>
          "are told, and later messages in it are refused. The link stays, so the tasks " <>
          "can start a new chain in a later turn. Messages that other chains of the link " <>
          "held are delivered, each checked against the limits as resume_chain does.",
      inputSchema: %{
        type: "object",
        properties: %{
          chain: %{type: "string", description: "The chain's id, such as c_7."},
          reason: %{type: "string", description: "Why, in a few words, which both tasks read."},
          pause: @pause
        },
        required: ["chain"]
      }
    }
  ]

  @doc "The tools' definitions, for `Joseph.MCP.Tools`."
  def definitions, do: @definitions

  @doc "The tools' names."
  def names, do: Enum.map(@definitions, & &1.name)

  @doc """
  Runs the tool `name` for `caller`. Returns `{:ok, result}` or
  `{:error, message}`, the message being text for the caller's agent.
  """
  def run(%Session{} = caller, "send_message", args) do
    attrs = %{
      to: args["to"],
      body: args["body"],
      reply_to: text(args["reply_to"]),
      expects_reply: args["expects_reply"] == true,
      key: text(args["key"])
    }

    caller |> Messages.send_message(attrs) |> answer()
  end

  def run(%Session{} = caller, "list_peers", _args),
    do: {:ok, %{peers: Enum.map(Messages.list_peers(caller), &peer/1)}}

  def run(%Session{} = caller, "link_tasks", args) do
    case Messages.link(caller, args["a"], args["b"], args["purpose"]) do
      {:ok, link} ->
        {:ok,
         %{
           link: link.id,
           tasks: [link.a_id, link.b_id],
           purpose: link.purpose,
           rule: link.rule
         }}

      error ->
        answer(error)
    end
  end

  def run(%Session{} = caller, "unlink_tasks", args) do
    case Messages.unlink(caller, args["a"], args["b"]) do
      {:ok, link} -> {:ok, %{link: link.id, ended: true}}
      error -> answer(error)
    end
  end

  def run(%Session{} = caller, "resume_chain", args) do
    extend = if is_integer(args["extend"]), do: args["extend"]
    caller |> Messages.resume_chain(args["chain"], extend, pause(args)) |> answer()
  end

  def run(%Session{} = caller, "end_chain", args) do
    caller
    |> Messages.end_chain(args["chain"], text(args["reason"]), pause(args))
    |> answer()
  end

  # Text that is no number is no pause the chain has had.
  defp pause(%{"pause" => pause}) when is_integer(pause), do: pause

  defp pause(%{"pause" => pause}) when is_binary(pause) do
    case Integer.parse(String.trim(pause)) do
      {pause, ""} -> pause
      _ -> 0
    end
  end

  defp pause(_args), do: :unsaid

  defp answer({:ok, result}), do: {:ok, result}
  defp answer({:error, reason}), do: {:error, message(reason)}

  defp peer(peer) do
    peer
    |> Map.update!(:chains, fn chains ->
      Enum.map(chains, fn chain -> Map.reject(chain, fn {_key, value} -> is_nil(value) end) end)
    end)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc "The text a refusal of `Joseph.Messages` gives the caller's agent."
  def message(:unanswered),
    do:
      "your peer's session took too long to answer. The message is recorded and is handed over " <>
        "when it can take it, so do not send it again."

  def message(:not_a_peer),
    do:
      "that task is not one of your peers, so nothing was sent. list_peers lists the tasks " <>
        "Joseph linked yours to; only Joseph can link another."

  def message({:peer_closed, status}),
    do:
      "your peer has #{status}, so it can no longer be sent messages and nothing was sent. " <>
        "Carry on without it, or ask Joseph with request_input if you need it."

  def message({:ambiguous_peer, name}),
    do: "more than one of your peers is called #{inspect(name)}; give its task ID instead."

  def message(:empty_body), do: "the message is empty, so nothing was sent."

  def message({:body_too_long, max}),
    do:
      "the message is longer than #{max} characters, so nothing was sent. Shorten it, or " <>
        "put the long part in a file and name the file."

  def message({:unmasked, _reason}),
    do:
      "the message could not be checked for secrets, so nothing was sent. Send a shorter or " <>
        "plainer message."

  def message({:unknown_message, ref}),
    do: "there is no message #{ref} between you and that peer, so nothing was sent."

  def message({:chain_ended, ref, reason}),
    do:
      "the chain #{ref} has ended (#{reason || "ended by Joseph"}), so nothing was sent. " <>
        "A message in a later turn without reply_to starts a new chain."

  def message({:message_limit, limit}),
    do:
      "your task has sent #{limit} messages in the last day, its limit, so nothing was " <>
        "sent. Joseph has been told."

  def message(:not_joseph), do: "only Joseph can do that."
  def message(:same_task), do: "a task cannot be linked to itself."
  def message(:no_purpose), do: "give the link a purpose: what the tasks may message about."

  def message({:not_linkable, id, :not_found}), do: "there is no task #{id}."

  def message({:not_linkable, id, :not_a_worker}),
    do: "#{id} is not a task, so it cannot be linked."

  def message({:not_linkable, id, {:closed, status}}),
    do: "the task #{id} has #{status}, so it cannot be linked."

  def message({:across_repositories, a, b}),
    do:
      "the tasks work on two repositories (#{a} and #{b}), and links across " <>
        "repositories are off (links.across_repositories in AGENTS.md). Nothing was " <>
        "linked. Relay what they need with send_to_task, or ask the user to turn the " <>
        "setting on."

  def message({:too_many_peers, who, limit}),
    do:
      "#{who} already has #{limit} links, the limit (limits.peers_per_task), so nothing " <>
        "was linked. Unlink one first."

  def message(:not_linked), do: "those tasks are not linked."

  def message({:unknown_chain, ref}), do: "there is no chain #{ref}."

  def message({:chain_not_paused, ref, status}),
    do: "the chain #{ref} is #{status}, not paused, so there is nothing to resume."

  def message({:pause_changed, ref}),
    do:
      "the chain #{ref} has gone on and paused again since the pause you gave, so nothing was " <>
        "done. What was decided was about the time before. The last chain_paused report about " <>
        "it has the pause it is in now: decide on that one, or ask the user about it."

  def message({:pause_unsaid, ref}),
    do:
      "the chain #{ref} has paused more than once, so nothing was done. Say with pause which " <>
        "one you mean, as the chain_paused report or the user's message gives it."

  def message({:unknown_ref, ref}), do: "#{inspect(ref)} is not an id the server gave."

  def message(other), do: "it could not be done: #{inspect(other)}"

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  defp text(_value), do: nil
end
