defmodule Joseph.Needs do
  @moduledoc """
  What waits for the user, as the rows of the "Needs you" group at the
  top of the task list.

  A row is one of two things. A question is a message of Joseph's with
  buttons (`notify_user` with `reactions`), kept in the `needs` table. A
  task is one that waits for an answer or is marked as needing a look,
  read from the sessions as they stand (`Joseph.Tasks.list_tasks/1` with
  `attention: true`).

  ## What a question waits for

  A question is about a task when Joseph named the task in `about`. A task
  the server only worked out from the turn ties nothing to it. Such a
  question *waits for the task's answer* (`waits`) when the task had a
  question of its own open as the message was sent
  (`Joseph.Sessions.open_question/1`), which a task that waits only for a
  permission request has not. It then lasts as long as the task's
  question does:

    * the task has no row of its own, so the task's question and Joseph's
      message about it are one row, also while the user's answer is on its
      way to the task. A task that is marked as needing a look has its row
      all the same;
    * a later question of Joseph's that waits for the same task takes its
      place (`replaced`);
    * when the task's question is over, because the task went on, asked
      something else or ended, the question is over too (`task`).

  Any other question stays until the user answers it or Joseph says it is
  over, whatever its task does short of being archived.

  ## The table

  The table is a projection of the logs. The session server calls
  `project/2` for each event as it inserts it, in the same transaction:

    * a `user_notified` event with `reactions` adds a question;
    * a `user_notified` event with `replaces`, the number of an earlier
      message, settles that message's question (`withdrawn`, or `replaced`
      when the new message has buttons of its own);
    * the user's choice of a button (`answered`) or reply to the message
      (`replied`) settles it, in whichever conversation the answer is sent
      (`Joseph.Replies` carries a reply to an earlier conversation's
      question);
    * an answer that is cancelled, dropped or left undelivered before
      Joseph had it, as when the conversation is reset with the answer
      still queued, opens the question again;
    * a task that leaves `waiting_input` or asks a new question settles
      the questions that waited for its answer, and a task that is
      archived settles every question about it (`task`).

  ## One answer

  A question is answered once. `admit/3` says whether an input of the
  user's may still answer the question it names, and the session server
  asks it in the transaction that queues the input, so that two answers
  sent at once cannot both be taken. A button is taken only while its
  question is open. A reply to a question of an earlier conversation is
  too, because it carries the question to an agent that never saw it. A
  reply in the conversation in use is always a message: it settles the
  question if that is open, and is otherwise read as any other reply.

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
      task = named_task(payload)
      # It waits for the task's answer if the task has a question open.
      waits = task != nil and Sessions.open_question(task) != nil
      if waits, do: settle(where(open(), [n], n.task_id == ^task.id and n.waits), "replaced", at)

      Repo.insert!(
        %Need{
          session_id: id,
          seq: seq,
          title:
            if(is_binary(payload["title"]), do: payload["title"]) ||
              default_title(payload["message"]),
          task_id: task && task.id,
          waits: waits,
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
        chosen = if is_binary(reply["chosen"]), do: reply["chosen"]
        how = if chosen, do: "answered", else: "replied"
        text = payload["text"] || payload["body"]
        settle(open(asked_in(reply, id), seq), how, at, said(text, chosen), chosen)

      _other ->
        :ok
    end

    :ok
  end

  # The user's answer never reached Joseph: its question is open again. The
  # answer is the input whose event settled the question, which is told by
  # the time, since a question is settled at the time of that event.
  def project(
        %Event{type: type, session_id: id, payload: %{"input_seq" => input}},
        %Session{kind: "coordinator"}
      )
      when type in ["input_cancelled", "input_dropped", "input_undelivered"] and
             is_integer(input) do
    queued =
      Repo.one(
        from e in Event,
          where:
            e.session_id == ^id and e.type == "input_queued" and e.sender == "user" and
              fragment("json_extract(?, '$.input_seq')", e.payload) == ^input,
          limit: 1
      )

    with %Event{payload: payload, inserted_at: at} <- queued,
         seq when is_integer(seq) <-
           get_in(payload, ["reaction", "message"]) || get_in(payload, ["reply_to", "message"]) do
      asked_in = asked_in(payload["reply_to"], id)

      Repo.update_all(
        from(n in Need,
          where:
            n.session_id == ^asked_in and n.seq == ^seq and n.settled_at == ^at and
              n.settled_how in ["answered", "replied"]
        ),
        set: [settled_at: nil, settled_how: nil, answer: nil, chosen: nil]
      )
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

  # A task that asks again has dropped the question it had open.
  def project(%Event{type: "input_requested", session_id: id} = event, %Session{kind: kind})
      when kind != "coordinator" do
    carried_on(id, where(open(), [n], n.task_id == ^id), event.inserted_at || DateTime.utc_now())
    :ok
  end

  def project(_event, _session), do: :ok

  # The task's question is over: so are the questions that waited for its
  # answer, and one the user answered no longer stands in for the task
  # (`covered/0`).
  defp carried_on(id, about, at) do
    settle(where(about, [n], n.waits), "task", at)
    Repo.update_all(from(n in Need, where: n.task_id == ^id and n.waits), set: [waits: false])
  end

  # The task a question is about: the first that Joseph named. Tasks the
  # server worked out from the turn (`tasks_source`) tie nothing to it,
  # because a question asked in a turn that answers a task's report need
  # not be about that task.
  defp named_task(%{"tasks_source" => "turn"}), do: nil

  defp named_task(payload),
    do: payload["tasks"] |> List.wrap() |> Enum.find(&is_binary/1) |> task()

  defp task(nil), do: nil
  defp task(id), do: Repo.get(Session, id)

  # The conversation a reply's question was asked in: an earlier one when
  # the reply names it, or the one the reply is sent to.
  defp asked_in(%{"session" => session}, _id) when is_binary(session), do: session
  defp asked_in(_reply, id), do: id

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

  ## One answer

  @doc """
  Whether an input the user sends to `session`, Joseph's, may still answer
  the question it names. `attrs` are the input's, as
  `Joseph.Sessions.send_input/2` takes them. The session server asks in
  the transaction that queues the input, so of two answers sent at once
  the second finds the question settled.

  A button (`:reaction`) is taken while its question is open, and so is a
  reply to a question of an earlier conversation (`:reply_to` with a
  `:session`). Anything else is `:ok`: a message that names no question, a
  button of a message from before the list was kept, and a reply in the
  conversation in use, which is read as a message when its question is
  settled. Returns `:ok` or `{:error, :question_settled}`.
  """
  def admit(%Session{kind: "coordinator", id: id}, "user", attrs) when is_map(attrs) do
    case attrs do
      %{reaction: %{message: seq}} when is_integer(seq) ->
        if settled?(id, seq), do: {:error, :question_settled}, else: :ok

      %{reply_to: %{session: asked_in, message: seq}}
      when is_binary(asked_in) and asked_in != id ->
        if open?(asked_in, seq), do: :ok, else: {:error, :question_settled}

      _other ->
        :ok
    end
  end

  def admit(_session, _sender, _attrs), do: :ok

  defp settled?(session_id, seq) do
    Repo.exists?(
      from n in Need,
        where: n.session_id == ^session_id and n.seq == ^seq and not is_nil(n.settled_at)
    )
  end

  ## Reading the list

  @doc """
  How the question that is message `seq` of `session_id` was settled with
  none of its buttons: a map with `:settled_how` (`replied`, `withdrawn`,
  `replaced` or `task`) and `:settled_at`, or `nil` for a question that is
  open or was answered with a button, and for a message that is none.
  The conversation draws such a message's buttons grey.
  """
  def closed(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    Repo.one(
      from n in Need,
        where:
          n.session_id == ^session_id and n.seq == ^seq and
            n.settled_how in ["replied", "withdrawn", "replaced", "task"],
        select: map(n, [:settled_how, :settled_at])
    )
  end

  def closed(_session_id, _seq), do: nil

  @doc "Whether message `seq` of the session `session_id` is a question still open."
  def open?(session_id, seq) when is_binary(session_id) and is_integer(seq),
    do: Repo.exists?(open(session_id, seq))

  def open?(_session_id, _seq), do: false

  @doc """
  Whether a question about the task `task_id` is still open. Such a task
  is not archived by the server, which would take the question off the
  list unanswered (`Joseph.Sessions.AutoArchive`).
  """
  def open_about?(task_id) when is_binary(task_id),
    do: Repo.exists?(where(open(), [n], n.task_id == ^task_id))

  @doc """
  How many rows `list/0` would give: the number beside the group's
  heading and, with the open permission requests, the yellow number.
  """
  def count, do: Repo.aggregate(open(), :count) + length(waiting())

  # The tasks with a row of their own, each with the question it has open
  # or `nil`. A task that is marked as needing a look always has one. A
  # task that waits has one for its own question, unless a question of
  # Joseph's stands for it (`covered/0`). A task that waits with no
  # question of its own waits for a permission request, which is a card
  # of its own and is counted there: the session's process lets the task
  # carry on as soon as neither is open.
  defp waiting do
    look = [attention: :look] |> Tasks.list_tasks() |> MapSet.new(& &1.id)
    covered = covered()

    [attention: true]
    |> Tasks.list_tasks()
    |> Enum.map(&{&1, Sessions.open_question(&1)})
    |> Enum.filter(fn {task, asked} ->
      task.id in look or (asked != nil and task.id not in covered)
    end)
  end

  # The tasks whose question a question of Joseph's stands for: one that
  # is open, or one the user answered whose answer is on its way to the
  # task. `waits` is taken off when the task's question is over.
  defp covered do
    Repo.all(
      from n in Need,
        where:
          not is_nil(n.task_id) and n.waits and
            (is_nil(n.settled_at) or n.settled_how in ["answered", "replied"]),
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
    tasks =
      for {task, asked} <- waiting() do
        %{
          id: "t-" <> task.id,
          kind: :task,
          title: task.name,
          project: Projects.of(task),
          at: (asked && asked.inserted_at) || task.updated_at,
          task: task,
          waits: asked != nil,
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
