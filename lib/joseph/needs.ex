defmodule Joseph.Needs do
  @moduledoc """
  What waits for the user, as the rows of the "Needs you" group at the
  top of the task list.

  A row is one of two things. A question is a message of Joseph's with
  buttons (`notify_user` with `reactions`), kept in the `needs` table. A
  task is one that waits for an answer or is marked as needing a look,
  read from the sessions as they stand (`Joseph.Tasks.list_tasks/1` with
  `attention: true`). A task that an open question is about has no row of
  its own, so a task's question and Joseph's message about it are one row.

  The table is a projection of the logs. The session server calls
  `project/2` for each event as it inserts it, in the same transaction:

    * a `user_notified` event with `reactions` adds a question, and
      settles an earlier open question about the same task (`replaced`);
    * a `user_notified` event with `replaces`, the number of an earlier
      message, settles that message's question (`withdrawn`, or `replaced`
      when the new message has buttons of its own);
    * the user's choice of a button (`answered`) or reply to the message
      (`replied`) settles it, in whichever conversation the answer is sent
      (`Joseph.Replies` carries a reply to an earlier conversation's
      question);
    * a task that leaves `waiting_input` settles the questions asked while
      it waited, and a task that is archived settles every question about
      it (`task`).

  Nothing is filled in from the logs of before the table existed, so only
  questions asked since then are listed.
  """

  import Ecto.Query

  alias Joseph.Needs.Need
  alias Joseph.Projects
  alias Joseph.Replies
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  @title_length 80
  @default_title_length 60

  @doc "The most characters a title given to `notify_user` may have."
  def title_length, do: @title_length

  @doc """
  Checks the title Joseph gave a message. Returns `{:ok, title}`, with
  `nil` for none, or `{:error, message}`.
  """
  def title(nil), do: {:ok, nil}

  def title(title) when is_binary(title) do
    title = title |> String.split() |> Enum.join(" ")

    cond do
      title == "" ->
        {:ok, nil}

      String.length(title) > @title_length ->
        {:error,
         "title is #{String.length(title)} characters and may have #{@title_length} at " <>
           "most. Nothing was sent."}

      true ->
        {:ok, title}
    end
  end

  def title(other), do: {:error, "title must be text, not #{inspect(other)}. Nothing was sent."}

  @doc """
  The title of a message that was given none: its first sentence, without
  the Markdown marks, cut to about #{@default_title_length} characters.
  """
  def default_title(message) when is_binary(message) do
    line = message |> String.split("\n", trim: true) |> Enum.find("", &(String.trim(&1) != ""))

    line
    |> String.split(~r/(?<=[.?!])\s+/u, parts: 2)
    |> hd()
    |> Replies.snippet(@default_title_length)
    |> case do
      "" -> "A question from Joseph"
      title -> title
    end
  end

  def default_title(_other), do: "A question from Joseph"

  ## Keeping the table

  @doc """
  Writes what `event`, of `session`, changes in the table, in the caller's
  transaction. An event that changes nothing is passed over.
  """
  def project(
        %Event{type: "user_notified", session_id: id, seq: seq, payload: payload} = event,
        %Session{kind: "coordinator"}
      ) do
    asks? = match?([_ | _], payload["reactions"])
    at = event.inserted_at || DateTime.utc_now()

    with old when is_integer(old) <- payload["replaces"] do
      settle(open(id, old), if(asks?, do: "replaced", else: "withdrawn"), at)
    end

    if asks? do
      task = payload["tasks"] |> List.wrap() |> Enum.find(&is_binary/1) |> task()
      if task, do: settle(where(open(), [n], n.task_id == ^task.id), "replaced", at)

      Repo.insert!(
        %Need{
          session_id: id,
          seq: seq,
          title:
            if(is_binary(payload["title"]), do: payload["title"]) ||
              default_title(payload["message"]),
          task_id: task && task.id,
          waits: task != nil and task.status == "waiting_input",
          inserted_at: at
        },
        on_conflict: :nothing
      )
    end

    :ok
  end

  def project(
        %Event{type: "input_queued", sender: "user", session_id: id, payload: payload} = event,
        %Session{kind: "coordinator"}
      ) do
    at = event.inserted_at || DateTime.utc_now()

    case payload do
      %{"reaction" => %{"message" => seq, "emoji" => emoji} = reaction} when is_integer(seq) ->
        settle(open(id, seq), "answered", at, reaction["label"] || emoji, emoji)

      %{"reply_to" => %{"message" => seq} = reply} when is_integer(seq) ->
        session = if is_binary(reply["session"]), do: reply["session"], else: id
        chosen = if is_binary(reply["chosen"]), do: reply["chosen"]
        how = if chosen, do: "answered", else: "replied"
        text = payload["text"] || payload["body"]
        settle(open(session, seq), how, at, said(text, chosen), chosen)

      _other ->
        :ok
    end

    :ok
  end

  def project(
        %Event{type: "status_changed", session_id: id, payload: payload} = event,
        %Session{kind: kind}
      )
      when kind != "coordinator" do
    at = event.inserted_at || DateTime.utc_now()
    about = where(open(), [n], n.task_id == ^id)

    cond do
      payload["to"] == "archived" -> settle(about, "task", at)
      payload["from"] == "waiting_input" -> carried_on(id, about, at)
      true -> :ok
    end

    :ok
  end

  def project(_event, _session), do: :ok

  # The task has its answer: the questions asked while it waited are over,
  # and one the user answered no longer stands in for the task (`covered/0`).
  defp carried_on(id, about, at) do
    settle(where(about, [n], n.waits), "task", at)
    Repo.update_all(from(n in Need, where: n.task_id == ^id and n.waits), set: [waits: false])
  end

  defp task(nil), do: nil
  defp task(id), do: Repo.get(Session, id)

  # What a reply said, for the row: the words of a button as they are,
  # and the opening of anything typed.
  defp said(text, chosen) when is_binary(text) and is_binary(chosen),
    do: text |> String.replace_prefix(chosen, "") |> String.trim() |> Replies.snippet()

  defp said(text, _chosen) when is_binary(text), do: Replies.snippet(text)
  defp said(_text, chosen), do: chosen

  defp open, do: from(n in Need, where: is_nil(n.settled_at))

  defp open(session_id, seq),
    do: where(open(), [n], n.session_id == ^session_id and n.seq == ^seq)

  defp settle(query, how, at, answer \\ nil, chosen \\ nil) do
    Repo.update_all(query,
      set: [settled_at: at, settled_how: how, answer: answer, chosen: chosen]
    )
  end

  ## Reading the list

  @doc "Whether message `seq` of the session `session_id` is a question still open."
  def open?(session_id, seq) when is_binary(session_id) and is_integer(seq),
    do: Repo.exists?(open(session_id, seq))

  def open?(_session_id, _seq), do: false

  @doc """
  How many rows `list/0` would give: the number beside the group's
  heading and, with the open permission requests, the yellow number.
  """
  def count do
    covered = covered()
    waiting = [attention: true] |> Tasks.list_tasks() |> Enum.count(&(&1.id not in covered))
    Repo.aggregate(open(), :count) + waiting
  end

  # The tasks with no row of their own: one that an open question is about,
  # and one that still waits while the user's answer is on its way to it.
  defp covered do
    Repo.all(
      from n in Need,
        where:
          not is_nil(n.task_id) and
            (is_nil(n.settled_at) or (n.waits and n.settled_how in ["answered", "replied"])),
        select: n.task_id
    )
  end

  @doc """
  The rows, newest first. Each is a map with:

    * `:id`, which is the row's for good (`q-` and the question's ID, or
      `t-` and the task's);
    * `:kind`, `:question` or `:task`;
    * `:title`, `:project` (a name or `nil`) and `:at`, when it was asked
      or the task last changed;
    * `:task`, the task it is about, as a session, or `nil`;
    * `:waits`, whether a task waits for it;
    * `:text`, the whole message, or what the task asked (`nil` for a
      task that asked nothing);
    * for a question, `:session_id` and `:seq` of the message,
      `:options` (its buttons, as `Joseph.Reactions.offered/1` gives
      them), `:conversation` (the number of the conversation it is in when
      that has ended, `nil` for the one in use) and `:settled`, `nil`
      while it is open.
  """
  def list do
    covered = covered()

    tasks =
      for task <- Tasks.list_tasks(attention: true), task.id not in covered do
        asked = Sessions.open_question(task)

        %{
          id: "t-" <> task.id,
          kind: :task,
          title: task.name,
          project: Projects.of(task),
          at: (asked && asked.inserted_at) || task.updated_at,
          task: task,
          waits: task.status == "waiting_input",
          text: asked && asked.payload["question"]
        }
      end

    Enum.sort_by(rows(Repo.all(open())) ++ tasks, & &1.at, {:desc, DateTime})
  end

  @doc """
  The row of the question that is message `seq` of `session_id`, settled
  or not, as `list/0` gives it, or `nil`.
  """
  def get(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    from(n in Need, where: n.session_id == ^session_id and n.seq == ^seq)
    |> Repo.all()
    |> rows()
    |> List.first()
  end

  def get(_session_id, _seq), do: nil

  defp rows([]), do: []

  defp rows(needs) do
    ids = needs |> Enum.flat_map(&[&1.session_id, &1.task_id]) |> Enum.uniq()
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})

    events =
      Repo.all(
        from e in Event,
          where:
            e.session_id in ^Enum.map(needs, & &1.session_id) and
              e.seq in ^Enum.map(needs, & &1.seq) and e.type == "user_notified"
      )
      |> Map.new(&{{&1.session_id, &1.seq}, &1})

    for need <- needs, event = events[{need.session_id, need.seq}] do
      task = sessions[need.task_id]
      asked_in = sessions[need.session_id]

      %{
        id: "q-" <> need.id,
        kind: :question,
        title: need.title,
        project:
          Enum.find(List.wrap(event.payload["projects"]), &is_binary/1) || Projects.of(task),
        at: need.inserted_at,
        task: task,
        waits: need.waits,
        text: event.payload["message"],
        session_id: need.session_id,
        seq: need.seq,
        options: Joseph.Reactions.offered(event),
        conversation: if(asked_in && Session.closed?(asked_in), do: asked_in.conversation),
        settled: need.settled_at && Map.take(need, [:settled_at, :settled_how, :answer, :chosen])
      }
    end
  end
end
