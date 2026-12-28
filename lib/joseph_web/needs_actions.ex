defmodule JosephWeb.NeedsActions do
  @moduledoc """
  What the user does in a row of the "Needs you" list besides pressing one
  of a question's own buttons: typing a reply (`reply/2`) and pressing a
  button that asks for something (`act/2`).

  Nothing is decided here. A reply to a question goes to Joseph as a reply
  to its message, and an answer to a task goes to the task. The buttons of
  a pull request and of two tasks whose messages are paused send Joseph
  the user's request in words (`Joseph.Needs.request/2`), and what is
  typed in such a row goes to Joseph after a line that says what it is
  about (`Joseph.Needs.remark/2`).

  A row is looked up among those on the page, so the words are about what
  the user was reading, and is checked once more as it is sent. A reply
  that is refused stays in its box, and the row says why.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias Joseph.Coordinator
  alias Joseph.Needs
  alias Joseph.Replies
  alias Joseph.Sessions
  alias JosephWeb.ComposerComponents
  alias JosephWeb.NeedsComponents

  @unanswered "No answer came in time, so this may or may not have been sent. If the row is still " <>
                "here in a moment, send it again: the same words are taken once."

  @doc "Sends what the user typed in the row `need`, from the form's params."
  def reply(socket, %{"need" => id, "body" => body} = params)
      when is_binary(id) and is_binary(body) do
    row = NeedsComponents.find(socket, id)

    cond do
      String.trim(body) == "" ->
        socket

      row == nil or not NeedsComponents.answerable?(row) ->
        note(socket, id, {:error, "Not sent: this no longer waits for an answer."})

      true ->
        key = ComposerComponents.message_key(params, if(row.kind == :question, do: row.seq))

        case send_reply(row, body, key, socket) do
          {:ok, to} ->
            socket
            |> push_event("needs:sent", %{form: NeedsComponents.form_id(row)})
            |> note(id, {:ok, "Sent to #{to}."})

          {:error, reason} ->
            note(socket, id, {:error, explain(reason)})
        end
    end
  end

  def reply(socket, _params), do: socket

  @doc """
  Sends what the button `do` of the row `need` asks for. On the row that
  several pull requests share, `merge` is for all of them that passed
  their checks.
  """
  def act(socket, %{"need" => id, "do" => action}) when is_binary(id) and is_binary(action) do
    row = NeedsComponents.find(socket, id)

    case row && send_action(row, action, socket) do
      {:ok, words} -> note(socket, id, {:ok, words})
      {:error, reason} -> note(socket, id, {:error, explain(reason)})
      _gone -> note(socket, id, {:error, "Not sent: this has changed since you opened it."})
    end
  end

  def act(socket, _params), do: socket

  defp send_reply(%{kind: :question} = row, body, key, socket) do
    reply_to = %{session: row.session_id, message: row.seq}

    to_joseph(socket, body, key, reply_to, fn session ->
      Needs.open?(row.session_id, row.seq) and Replies.resolve(session.id, reply_to) != :error
    end)
  end

  defp send_reply(%{kind: :task, chain: nil, task: task} = row, body, key, socket) do
    # The task may have carried on, or asked something else, since.
    asked = Sessions.open_question(Sessions.get_session(task.id))

    if (asked && asked.seq) == row.asked,
      do: to_task(task, body, key, socket),
      else: {:error, :settled}
  end

  defp send_reply(row, body, key, socket),
    do: to_joseph(socket, Needs.remark(row, body), key)

  # Typed by nobody, so the row says that the task gets a message.
  defp send_action(
         %{kind: :task, chain: nil, task: %{attention: "turn_failed"} = task},
         "carry_on",
         socket
       ) do
    key = "carry_on:#{DateTime.to_unix(task.updated_at, :microsecond)}"

    with {:ok, to} <- to_task(task, "Please carry on.", key, socket),
         do: {:ok, "Asked #{to} to carry on."}
  end

  defp send_action(row, action, socket) do
    rows = if row.kind == :pull_requests, do: NeedsComponents.passed(row), else: [row]

    with {:ok, words, key} <- Needs.request(action, rows),
         {:ok, _joseph} <- to_joseph(socket, words, key) do
      {:ok, "Sent to Joseph. " <> done(action)}
    end
  end

  defp done(action) when action in ["merge", "fix"],
    do: "The row comes back if nothing has happened in an hour."

  defp done(_action), do: "The row comes back if nothing has happened in ten minutes."

  defp to_joseph(socket, body, key, reply_to \\ nil, open? \\ fn _session -> true end) do
    Sessions.answered(fn ->
      with {:ok, session} <- Coordinator.ensure_started(),
           true <- open?.(session) || {:error, :settled},
           {:ok, _input} <-
             Coordinator.send_message(body, %{
               device: socket.assigns.current_device.id,
               reply_to: reply_to,
               idempotency_key: key
             }) do
        {:ok, "Joseph"}
      end
    end)
  end

  defp to_task(task, body, key, socket) do
    with {:ok, _input} <-
           Sessions.answered(fn ->
             Sessions.send_input(task.id, %{
               body: body,
               sender: "user",
               device: socket.assigns.current_device.id,
               idempotency_key: key
             })
           end) do
      {:ok, "the task #{task.name || "with no name"}"}
    end
  end

  defp explain(:unanswered), do: @unanswered

  defp explain(reason) when reason in [:settled, :question_settled],
    do: "Not sent: this has been answered, or is no longer open."

  defp explain(_reason), do: "Not sent: the session takes no messages now."

  # What came of it, under the row's box and read out by the page's own
  # status line, as the row may be gone by then.
  defp note(socket, id, {_how, text} = note) do
    socket
    |> assign(:needs_notes, Map.put(socket.assigns.needs_notes, id, note))
    |> assign(:task_action_status, text)
  end
end
