defmodule JosephWeb.NeedsActions do
  @moduledoc """
  Sends what the user presses or types in a row of the "Needs you" list.

  Every row has a key (`key/1`), which its buttons and its text box send
  back. It names what the user was looking at, down to the commit, the
  question or the pause, so the list as it stands by then is not
  consulted. `Joseph.Needs.admit/3` refuses an answer to a matter that is
  over or has one, in the transaction that would queue it.
  """

  import JosephWeb.JosephComponents, only: [pr_label: 1]

  alias Joseph.Coordinator
  alias Joseph.Messages
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @doc "What an answer given in `row` is about, as `send/3` takes it."
  def key(%{kind: :question} = row), do: "question:#{row.session_id}:#{row.seq}"
  def key(%{kind: :chain, chain: chain}), do: "chain:#{chain.chain}:#{chain.pauses}"
  def key(%{keys: [key | _]}), do: key
  def key(%{kind: :task} = row), do: "message:#{row.task.id}"
  def key(%{kind: :pull_request} = row), do: "address:#{row.url}"

  @doc """
  The words that the button `action` of a pull request's row sends for it.
  """
  def words("merge", key), do: "Merge #{pull(key)}."
  def words("fix", key), do: "Have the failed checks of #{pull(key)} fixed."

  defp pull("pull:" <> pull) do
    "P" <> label = pull |> String.split("@") |> hd() |> pr_label()
    "p" <> label
  end

  @doc """
  Sends `words` to whoever waits for them, or does what the button of a
  paused chain says (`"resume"` or `"end"`). `meta` has the `:device` and an
  `:idempotency_key`, for words that answer no matter and that nothing else
  keeps from being sent twice. Returns `:ok`, or `{:error, message}` with
  words for the user.
  """
  def send(key, words, meta) do
    meta = Map.put(meta, :sender, "user")

    case Sessions.answered(fn -> route(key, words, meta) end) do
      {:ok, _sent} -> :ok
      # The same answer again, from a second tap.
      {:error, {:answered, ^words}} -> :ok
      {:error, reason} -> {:error, explain(reason)}
    end
  end

  defp route("question:" <> question, words, meta) do
    with [id, seq] <- String.split(question, ":"), {seq, ""} <- Integer.parse(seq) do
      Coordinator.send_message(words, Map.put(meta, :reply_to, %{session: id, message: seq}))
    else
      _ -> {:error, :question_settled}
    end
  end

  defp route("task:" <> question, words, meta) do
    with [id, seq] <- String.split(question, ":"), {seq, ""} <- Integer.parse(seq) do
      Sessions.send_input(id, Map.merge(meta, %{body: words, question: seq}))
    else
      _ -> {:error, :question_settled}
    end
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

  defp route("chain:" <> pause, action, _meta) do
    with [chain, number] <- String.split(pause, ":"),
         {number, ""} <- Integer.parse(number),
         {:ok, joseph} <- Coordinator.ensure_started() do
      case action do
        "resume" -> Messages.resume_chain(joseph, chain, nil, number)
        "end" -> Messages.end_chain(joseph, chain, "ended by the user", number)
      end
    end
  end

  defp to_task(task, false, words, meta),
    do: Sessions.send_input(task.id, Map.put(meta, :body, words))

  defp to_task(task, true, words, meta) do
    Coordinator.send_message("About the task #{task.name || task.id}: #{words}", meta)
  end

  @doc """
  Whether `reason` says that nothing was sent because of what the message
  answers, or fails to: the box keeps it then.
  """
  def refused?(reason) when is_tuple(reason), do: elem(reason, 0) in [:answered, :question_open]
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
