defmodule JosephWeb.NeedsActions do
  @moduledoc """
  Sends the user's answer to a row of the "Needs you" list: a button of
  the row, or a message from the message box that replies to it.

  Every row has a key (`key/1`), which its buttons send and which the
  reply keeps while it is written (`reply/3`). It names what the user was
  looking at, down to the commit, the question or the pause, so the list
  as it stands by then is not consulted. `Joseph.Needs.admit/3` refuses an
  answer to a matter that is over or has one, in the transaction that
  would queue it. A typed reply to a message of Joseph's is the exception:
  it is sent all the same, as a further reply.
  """

  import JosephWeb.JosephComponents, only: [pr_label: 1]

  alias Joseph.Coordinator
  alias Joseph.Messages
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Replies
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @doc "What an answer given in `row` is about, as `send/3` takes it."
  def key(%{kind: :question} = row), do: "question:#{row.session_id}:#{row.seq}"
  def key(%{kind: :chain, chain: chain}), do: "chain:#{chain.chain}:#{chain.pauses}"
  def key(%{keys: [key | _]}), do: key
  def key(%{kind: :task} = row), do: "message:#{row.task.id}"
  def key(%{kind: :pull_request} = row), do: "address:#{row.url}"

  @doc """
  The words that the button `action` of a row sends: a pull request's says
  what to do with it, and a paused chain's is the action itself.
  """
  def words("merge", key), do: "Merge #{pull(key)}."
  def words("fix", key), do: "Have the failed checks of #{pull(key)} fixed."
  def words(action, _key), do: action

  defp pull("pull:" <> pull) do
    "P" <> label = pull |> String.split("@") |> hd() |> pr_label()
    "p" <> label
  end

  @doc """
  The reply that the message box holds while the user answers `key`, as
  `{:ok, %{key: key, quote: text}}`, where the text says what is answered.
  A message of Joseph's is quoted, whether or not it has a row. Anything
  else is named from its row in `rows`, and if that has gone the text says
  so: the send is then refused.
  """
  def reply("question:" <> question = key, joseph, _rows) do
    with [id, seq] <- String.split(question, ":"),
         {seq, ""} <- Integer.parse(seq),
         {:ok, reply} <- Replies.resolve(joseph, %{session: id, message: seq}) do
      {:ok, %{key: key, quote: reply.quote}}
    else
      _ -> :error
    end
  end

  def reply(key, _joseph, rows) do
    row = Enum.find(rows, &(key(&1) == key))
    {:ok, %{key: key, quote: if(row, do: about(row), else: "something that has left the list")}}
  end

  defp about(%{kind: :pull_request} = row) do
    commit = if row.head, do: " at #{String.slice(row.head, 0, 7)}"
    "#{pr_label(row.url)}#{commit}, #{row.title}"
  end

  defp about(row),
    do: Enum.join(["the task #{row.title || "without a name"}" | List.wrap(row.text)], ": ")

  @doc """
  The session that a message with the answer to `key` goes to, which its
  files are stored for: the task that waits, or Joseph.
  """
  def recipient("task:" <> question), do: question |> String.split(":") |> hd() |> open_task()
  def recipient("message:" <> id), do: open_task(id)
  def recipient(_key), do: Coordinator.ensure_started()

  defp open_task(id) do
    task = Sessions.get_session(id)
    if task && not Session.closed?(task), do: {:ok, task}, else: Coordinator.ensure_started()
  end

  @doc """
  Does what a button of a row says, as `deliver/3` does with its words, or
  with `"resume"` or `"end"` for a paused chain. Returns `:ok`, or
  `{:error, message}` with words for the user.
  """
  def send(key, words, meta) do
    case Sessions.answered(fn -> deliver(key, words, meta) end) do
      {:ok, _sent} -> :ok
      # The same answer again, from a second tap.
      {:error, {:answered, ^words}} -> :ok
      {:error, reason} -> {:error, explain(reason)}
    end
  end

  @doc """
  Sends `words` to whoever waits for the answer to `key`. `meta` is what
  `Joseph.Coordinator.send_message/2` takes, and so is what this returns.
  """
  def deliver(key, words, meta), do: route(key, words, Map.put(meta, :sender, "user"))

  defp route("question:" <> question, words, meta) do
    with {id, seq} <- numbered(question),
         do:
           Coordinator.send_message(words, Map.put(meta, :reply_to, %{session: id, message: seq}))
  end

  defp route("task:" <> question, words, meta) do
    with {id, seq} <- numbered(question),
         do: Sessions.send_input(id, Map.merge(meta, %{body: words, question: seq}))
  end

  defp route("pull:" <> _ = key, words, meta),
    do: Coordinator.send_message(words, Map.put(meta, :pull, key))

  defp route("address:" <> url, words, meta),
    do: Coordinator.send_message("About #{url}: #{words}", meta)

  # A task that has stopped goes on with what the user says to it. One
  # that has ended takes no message, so Joseph gets it.
  defp route("message:" <> id, words, meta) do
    case Sessions.get_session(id) do
      %Session{kind: "coordinator"} -> {:error, :question_settled}
      nil -> {:error, :question_settled}
      task -> to_task(task, Session.closed?(task), words, meta)
    end
  end

  defp route("chain:" <> pause, action, _meta) when action in ["resume", "end"] do
    with [chain, number] <- String.split(pause, ":"),
         {number, ""} <- Integer.parse(number),
         {:ok, joseph} <- Coordinator.ensure_started() do
      case action do
        "resume" -> Messages.resume_chain(joseph, chain, nil, number)
        "end" -> Messages.end_chain(joseph, chain, "ended by the user", number)
      end
    end
  end

  # A key that no row has.
  defp route(_key, _words, _meta), do: {:error, :question_settled}

  defp numbered(question) do
    with [id, seq] <- String.split(question, ":"), {seq, ""} <- Integer.parse(seq) do
      {id, seq}
    else
      _ -> {:error, :question_settled}
    end
  end

  defp to_task(task, false, words, meta),
    do: Sessions.send_input(task.id, Map.put(meta, :body, words))

  defp to_task(task, true, words, meta) do
    Coordinator.send_message("About the task #{task.name || task.id}: #{words}", meta)
  end

  @doc """
  Whether `words`, sent now to `session` (`recipient/1`), would be taken as
  the answer to `key`: `{:ok, _}`, or the refusal that `deliver/3` would
  give. It is asked before the message's files are stored.
  """
  def admit("question:" <> question, session, words) do
    with {id, seq} <- numbered(question),
         do: Needs.admit(session, "user", %{text: words, reply_to: %{session: id, message: seq}})
  end

  def admit("task:" <> question, _session, words) do
    with {id, seq} <- numbered(question),
         do: Needs.admit(Sessions.get_session(id), "user", %{text: words, question: seq})
  end

  def admit("pull:" <> _ = key, session, words),
    do: Needs.admit(session, "user", %{text: words, pull: key})

  def admit(_key, _session, _words), do: {:ok, nil}

  @doc """
  Whether `reason` says that nothing was sent because of what the message
  answers, or fails to: the box keeps it then.
  """
  def refused?(reason) when is_tuple(reason),
    do: elem(reason, 0) in [:answered, :question_open, :not_accepting_input]

  def refused?(reason), do: reason in [:question_settled, :unconfirmed, :no_commit]

  @doc "Why an answer was not sent, in words for the user."
  def explain({:answered, _words} = reason), do: Reactions.explain(reason)
  def explain(reason) when reason in [:unconfirmed, :no_commit], do: Reactions.explain(reason)

  def explain({:question_open, _seq, _question}),
    do: "Not sent: the task has asked a question since, and waits for the answer to that."

  def explain(:unanswered) do
    "No answer came in time, so this may or may not have been sent. See whether the row " <>
      "changes before you send it again."
  end

  def explain(reason)
      when reason == :question_settled
      when elem(reason, 0) in [:pause_changed, :chain_not_paused, :unknown_chain] do
    "Not sent: this has changed since the page showed it. Look at the list again."
  end

  def explain({:not_accepting_input, _status}), do: "Not sent: the task takes no more messages."
  def explain(_other), do: "This could not be sent. Try again in a moment."
end
