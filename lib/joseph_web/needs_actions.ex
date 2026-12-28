defmodule JosephWeb.NeedsActions do
  @moduledoc """
  What the user does in a row of the "Needs you" list besides pressing one
  of a question's own buttons: typing a reply (`reply/2`) and pressing a
  button that asks for something (`act/2`).

  A reply to a question goes to Joseph as a reply to its message, and an
  answer to a task goes to the task. The buttons of a pull request and of
  two tasks whose messages are paused send Joseph the user's request in
  words (`Joseph.Needs.request/2`), and what is typed in such a row goes
  to Joseph after a line that says what it is about
  (`Joseph.Needs.remark/2`).

  Each press and each reply submits the row's decision reference
  (`Joseph.Needs.Decision`), which says what the user had in front of
  them. It is compared with the row on the page here, and with the list as
  it stands in the transaction that queues the message
  (`Joseph.Needs.admit/3`). When they differ nothing is sent, the row says
  what changed, and a reply stays in its box. The page is then told the
  new reference (`needs:refused`), so that sending the words again is an
  answer to what the row says now.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3, put_flash: 3]

  alias Joseph.Coordinator
  alias Joseph.Needs
  alias Joseph.Needs.Decision
  alias Joseph.Sessions
  alias JosephWeb.ComposerComponents
  alias JosephWeb.NeedsComponents

  @unanswered "No answer came in time, so this may or may not have been sent. If the row is still " <>
                "here in a moment, send it again: the same words are taken once."
  @kept " Your words are still in the box. Read the row again, and send them if they still fit."
  @moved " Your words are in the message box."
  @look " Read the row again before you press."

  @doc "Sends what the user typed in the row `need`, from the form's params."
  def reply(socket, %{"need" => id, "body" => body} = params)
      when is_binary(id) and is_binary(body) do
    row = NeedsComponents.find(socket, id)
    refs = Decision.split(params["decision"])

    cond do
      String.trim(body) == "" ->
        socket

      # Taken just before the connection dropped, say.
      sent([params["key"]]) != [] ->
        socket |> sent_event(id, params) |> note(id, {:ok, "This was sent already."})

      row == nil or not NeedsComponents.answerable?(row) or not same?(refs, [row]) ->
        refuse(socket, id, params, refs, row)

      true ->
        key = Sessions.free_key("user", ComposerComponents.message_key(params))

        case send_reply(row, body, key, refs, socket) do
          {:ok, words} ->
            socket |> sent_event(id, params) |> note(id, {:ok, words})

          {:error, reason} when reason in [:decision_changed, :question_settled] ->
            socket = NeedsComponents.load(socket)
            refuse(socket, id, params, refs, NeedsComponents.find(socket, id))

          {:error, reason} ->
            note(socket, id, {:error, explain(reason)})
        end
    end
  end

  def reply(socket, _params), do: socket

  @doc """
  Sends what the button `do` of the row `need` asks for. On the row that
  several pull requests share, `merge` is for those whose references the
  button has, which are all that passed their checks.
  """
  def act(socket, %{"need" => id, "do" => action} = params)
      when is_binary(id) and is_binary(action) do
    refs = Decision.split(params["decision"])
    row = NeedsComponents.find(socket, id)
    rows = decided(row, action)

    with true <- same?(refs, rows) || {:error, :decision_changed},
         {:ok, words} <- send_action(rows, action, decision(row, action, refs), socket) do
      note(socket, id, {:ok, words})
    else
      {:error, reason} when reason in [:decision_changed, :question_settled] ->
        socket = NeedsComponents.load(socket)
        rows = decided(NeedsComponents.find(socket, id), action)
        look = if(rows == [], do: "", else: @look)
        note(socket, id, {:error, "Not sent: " <> changed(refs, rows) <> look})

      {:error, reason} ->
        note(socket, id, {:error, explain(reason)})

      :error ->
        note(socket, id, {:error, "Not sent: the row no longer offers this."})
    end
  end

  def act(socket, _params), do: socket

  @doc """
  Which of `keys`, given by the `RowReply` hook to what was typed in a row,
  belong to a message the server has. The page asks when it connects, since
  the word that a message was taken may have been lost with the connection
  before. It then drops the words it kept, so a message that was cancelled
  or lost before it arrived does not count.
  """
  def sent(keys) when is_list(keys) do
    keys =
      for <<_::binary-size(32)>> = key <- Enum.take(keys, 100), key =~ ~r/\A[0-9a-f]{32}\z/ do
        key
      end

    found = Sessions.inputs_with_keys("user", Enum.map(keys, &("composed:" <> &1)))
    Enum.filter(keys, &(("composed:" <> &1) in found))
  end

  def sent(_other), do: []

  # The rows that a button of `row` is about.
  defp decided(nil, _action), do: []
  defp decided(%{kind: :pull_requests} = row, "merge"), do: NeedsComponents.passed(row)
  defp decided(%{kind: :pull_requests}, _action), do: []
  defp decided(row, _action), do: [row]

  defp same?(refs, rows),
    do: refs != [] and Enum.sort(refs) == Enum.sort(references(rows))

  defp references(rows), do: Enum.flat_map(rows, &Decision.split(&1.decision))

  # What the message says it decides. The row of several pull requests is
  # about all of them, and the server checks that they still are all.
  defp decision(%{kind: :pull_requests}, action, refs),
    do: %{action: action, refs: refs, whole: true}

  defp decision(_row, action, refs), do: %{action: action, refs: refs}

  defp send_reply(%{kind: :question} = row, body, key, refs, socket) do
    meta = %{
      idempotency_key: key,
      reply_to: %{session: row.session_id, message: row.seq},
      decision: decision(row, "answer", refs)
    }

    with {:ok, joseph} <- to_joseph(socket, body, meta), do: {:ok, "Sent to #{joseph}."}
  end

  defp send_reply(%{kind: :task, chain: nil, task: task} = row, body, key, refs, socket) do
    with {:ok, to} <- to_task(task, body, key, decision(row, "reply", refs), socket),
         do: {:ok, "Sent to #{to}."}
  end

  defp send_reply(row, body, key, refs, socket) do
    meta = %{idempotency_key: key, decision: decision(row, "remark", refs)}

    with {:ok, joseph} <- to_joseph(socket, Needs.remark(row[:rows] || [row], body), meta),
         do: {:ok, "Sent to #{joseph}. #{done("remark")}"}
  end

  # The key comes from the action and the references, so that a second
  # press, here or on another device, is the same request.
  defp send_action(rows, action, %{refs: refs} = decision, socket) do
    hash = :crypto.hash(:sha256, Enum.join(Enum.sort(refs), " "))
    key = "needs:#{action}:#{Base.encode16(hash, case: :lower)}"

    with {:ok, words} <- Needs.request(action, rows) do
      case rows do
        [%{kind: :task, chain: nil, task: task}] ->
          # Typed by nobody, so the row says that the task gets a message.
          with {:ok, to} <- to_task(task, words, key, decision, socket),
               do: {:ok, "Asked #{to} to carry on."}

        _others ->
          with {:ok, _joseph} <-
                 to_joseph(socket, words, %{idempotency_key: key, decision: decision}),
               do: {:ok, "Sent to Joseph. " <> done(action)}
      end
    end
  end

  defp done(action) when action in ["merge", "fix"],
    do: "The row comes back if nothing has happened in an hour."

  defp done(_action), do: "The row comes back if nothing has happened in ten minutes."

  defp to_joseph(socket, body, meta) do
    meta = Map.put(meta, :device, socket.assigns.current_device.id)

    with {:ok, input} <- Sessions.answered(fn -> Coordinator.send_message(body, meta) end),
         :ok <- still_going(input),
         do: {:ok, "Joseph"}
  end

  # The key finds a request that was made before. One that was lost since
  # is not sent again by a page that still shows the row as it was then.
  defp still_going(%{state: state}) when state in ["cancelled", "dropped", "undelivered"],
    do: {:error, :decision_changed}

  defp still_going(_input), do: :ok

  defp to_task(task, body, key, decision, socket) do
    with {:ok, input} <-
           Sessions.answered(fn ->
             Sessions.send_input(task.id, %{
               body: body,
               sender: "user",
               device: socket.assigns.current_device.id,
               idempotency_key: key,
               decision: decision
             })
           end),
         :ok <- still_going(input) do
      {:ok, "the task #{task.name || "with no name"}"}
    end
  end

  defp explain(:unanswered), do: @unanswered
  defp explain(_reason), do: "Not sent: the session takes no messages now."

  # The box is emptied of the words that had this key, and of no others.
  defp sent_event(socket, id, params),
    do: push_event(socket, "needs:sent", %{form: NeedsComponents.form_id(id), key: params["key"]})

  defp refuse(socket, id, params, refs, row) do
    socket =
      if row do
        push_event(socket, "needs:refused", %{
          form: NeedsComponents.form_id(id),
          key: params["key"],
          decision: row.decision,
          about: NeedsComponents.about(row)
        })
      else
        socket
      end

    text = "Not sent: " <> changed(refs, List.wrap(row))
    note(socket, id, {:error, text <> if(row, do: @kept, else: @moved)})
  end

  # What is no longer as it was, in words: `refs` are the references the
  # user decided on, and `rows` what the list has in their place.
  defp changed(refs, rows) do
    was = by_subject(refs)
    is = by_subject(references(rows))

    cond do
      was == %{} ->
        "the page was out of date."

      map_size(is) == 0 ->
        gone(Map.values(was))

      Map.keys(was) != Map.keys(is) ->
        "the pull requests are not the same ones any more." <>
          listed(" No longer among them: ", Map.drop(was, Map.keys(is))) <>
          listed(" New: ", Map.drop(is, Map.keys(was)))

      true ->
        differences =
          for {subject, old} <- was, new = is[subject], old != new, do: difference(old, new, rows)

        if differences == [],
          do: "this has just been answered, or has changed.",
          else: Enum.join(differences, "; ") <> "."
    end
  end

  defp by_subject(refs),
    do: for(ref <- refs, parsed = Decision.parse(ref), into: %{}, do: {parsed.subject, parsed})

  defp listed(_words, none) when map_size(none) == 0, do: ""
  defp listed(words, some), do: words <> Enum.map_join(Map.keys(some), ", ", &named/1) <> "."

  defp named("pr:https://github.com/" <> path), do: String.replace(path, "/pull/", " #")
  defp named(_subject), do: "this"

  defp gone([%{subject: subject} = old]) do
    case Decision.taken([subject])[{subject, old.version}] do
      %{count: count, lost: nil} when count > old.attempt ->
        "this was decided a moment ago, here or on another device."

      _ ->
        case subject do
          "question:" <> _ -> "this has been answered, or is no longer open."
          "pr:" <> _ -> "#{named(subject)} no longer waits for you."
          "chain:" <> _ -> "the exchange is no longer paused."
          _task -> "the task no longer waits for this."
        end
    end
  end

  defp gone(_several), do: "the pull requests are not the same ones any more."

  defp difference(%{subject: "pr:" <> _} = old, new, _rows) do
    pull = named(old.subject)

    cond do
      old.version != new.version ->
        "#{pull} has new commits: it was at #{NeedsComponents.short(old.version)} and is now " <>
          "at #{NeedsComponents.short(new.version)}"

      old.state != new.state ->
        "#{pull} had “#{NeedsComponents.checks(old.state)}” and now has " <>
          "“#{NeedsComponents.checks(new.state)}”"

      true ->
        "you asked for something about #{pull} already, and it is still open"
    end
  end

  defp difference(%{version: same}, %{version: same}, _rows),
    do: "you decided this once already, and nothing has come of it"

  defp difference(%{subject: "chain:" <> _}, _new, _rows),
    do: "the tasks carried on and were paused again"

  defp difference(_old, _new, [%{asked: seq} | _]) when is_integer(seq),
    do: "the task now asks something else"

  defp difference(_old, _new, _rows), do: "the task has gone on and stopped again"

  # What came of it, under the row's box and read out by the page's own
  # status line, as the row may be gone by then. A refusal is scrolled into
  # view, since on a phone the line can be behind the pager. One whose row
  # has gone has nowhere to be read, so it is a notice at the top of the
  # page.
  defp note(socket, id, {how, text} = note) do
    socket
    |> assign(:needs_notes, Map.put(socket.assigns.needs_notes, id, note))
    |> assign(:task_action_status, text)
    |> noted(id, how, text)
  end

  defp noted(socket, _id, :ok, _text), do: socket

  defp noted(socket, id, :error, text) do
    if NeedsComponents.find(socket, id),
      do: push_event(socket, "needs:noted", %{row: "need-#{id}"}),
      else: put_flash(socket, :error, text)
  end
end
