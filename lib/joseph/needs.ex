defmodule Joseph.Needs do
  @moduledoc """
  What waits for the user, as the rows of the "Needs you" group at the
  top of the task list.

  A row is one of three things:

    * a question, which is a message of Joseph's with buttons
      (`notify_user` with `reactions`);
    * a task that waits for an answer to a question of its own, or is
      marked as needing a look, read from the sessions as they stand
      (`Joseph.Tasks.list_tasks/1`), or two tasks whose messages to each
      other a limit paused;
    * the pull request of a task that has ended.

  Questions and pull requests are kept in the `needs` table. A row there
  is open until it is settled, and `settled_how` says how that came
  about. Joseph can say that a question stands for one of the other rows
  (`stands_for`), and the question is then the row.

  ## The table

  Most of the table is a projection of the logs. The session server calls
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
      still queued, opens the question again, unless what it was about is
      over by then;
    * a task's events settle the questions that waited for it, as the
      next section says;
    * a `pr_recorded` event adds the task's pull request.

  The rest is in no log: what Joseph changes with `needs_you`
  (`needs_you/3`), the user's Now button (`now/2`) and what the timed
  look finds (`check/2`, `pull_requests/3`). Each of these writes is one
  update that names only rows that are still open, so it cannot undo an
  answer that arrives at the same moment. `subscribe/0` gives a page
  `{:needs_changed, messages}` after each, with the messages whose
  questions closed.

  Nothing is filled in from the logs of before the table existed, so only
  questions asked since then are listed.

  ## What a question waits for

  A question is about the tasks that Joseph named in `about`. A task the
  server only worked out from the turn ties nothing to it. A question
  *waits for a task's answer* (`waits`) when Joseph said that it stands
  for the task, as the next section says, and the task had a question of
  its own open as the message was sent (`Joseph.Sessions.open_question/1`),
  which a task that waits only for a permission request has not. It then
  lasts as long as the task's question does:

    * the task's question and Joseph's message about it are one row, also
      while the user's answer is on its way to the task. That holds for
      each task it stands for. A task that is marked as needing a look has
      its row all the same;
    * a later question of Joseph's that waits for one of the same tasks
      takes its place (`replaced`), whatever other tasks it stands for;
    * when the task's question is over, because the task went on, asked
      something else or ended, the question is over too (`task`), or waits
      for the next of the tasks it stands for whose question is still open.

  Any other question stays until the user answers it or Joseph says it is
  over, whatever its task does short of being archived: the archive takes
  the questions about the task off the list (`task`).

  ## What a question stands for

  A question takes the place of a task that waits or has stopped, a paused
  exchange or a pull request only when Joseph said so with `stands_for` as
  it sent it. The question keeps what it stands for as that was at the
  moment (`stands_for/2`): the question a task asked or the event that
  stopped it, how often the exchange had paused, and the head commit and
  state of the pull request. It takes the place of just that, and of
  nothing that comes later. It does so while it is open and while the
  user's answer holds: on its way to Joseph, and for ten minutes from when
  Joseph has it. One that was sent straight to Later stands for nothing
  until it is back (`stands?/4`).

  When the pull request has another commit or state, or is merged or
  closed, the question is over (`changed`), and Joseph is told. An answer
  to it would be about something the user was not shown. The checks of the
  same commit may start and pass meanwhile, since that is what a question
  asked before them waits for.

  A question that only names the task in `about`, or has the address in
  its text, leaves the row where it is, since nobody can tell from that
  whether its answer decides the matter. A row too many is better than a
  decision that nobody sees.

  ## One decision, once

  What the user presses or types in a row is taken only for what the row
  said at the time. Each row has a `:decision`, a reference that names the
  thing and its version, such as a pull request and its head commit
  (`Joseph.Needs.Decision`). The page submits it with the press or the
  words, and the input carries it to the session server. `admit/3`
  compares it there with the list as it stands, in the transaction that
  queues the input, and the same transaction writes down that the decision
  was taken. A second press, on this device or another, finds the row gone
  or changed, and nothing is sent. The page then says what is different.

  From then on the decision follows its input. It holds while the input is
  on its way, however long that is, and then for the time that Joseph or
  the task has to act on it. When the input is cancelled or lost, the
  decision is too, and the row is back at once with a reference of its own
  and the words that were not sent (`:unsent`). `Joseph.Needs.Decision`
  has the rule.

  A reply to a task is looked at once more before it is delivered. If the
  task has asked something else since, the session server cancels the
  reply (`Joseph.Needs.Decision.outdated/1`), because the task would read
  it as the answer to that.

  A question of Joseph's is answered once in the same way, since the input
  that answers it settles it. The buttons under the message in the
  conversation send the same reference (`reference/2`). A button without
  one, from a page that was open during an update, is taken only for a
  question that was never answered. A reply in the conversation in use is
  always a message: it settles the question if that is open, and is
  otherwise read as any other reply.

  ## Later

  A row with a date in `until` is in Later: it is listed under the rows
  and not counted. There are three ways in. Joseph sends a question with
  `later`, which says what brings it back: a date, a task to wait for, a
  pull request to wait for, a condition in words, or several. Joseph
  sends it with `default`, what it does when nobody answers, which makes
  the question optional. Or Joseph moves a row there with `needs_you`,
  because the user put it off.

  `check/2`, which `Joseph.Needs.Watch` runs each minute, works out which
  rows are due: the date has come, the task has ended, or the pull
  request is no longer open. A row with no date of its own is given one
  two weeks on, so every row in Later is looked at again. A row that is
  due comes back into the list as if new, and the user is notified. An
  optional question lapses instead, seven days after it was asked: it is
  settled as `lapsed` and Joseph is told to go on with the default.
  Nothing lapses while Joseph cannot be told.

  In two things a row in Later is unlike a row in the list. A question
  that is sent there waits for no task's answer, so it never hides a task
  that waits: only a question the user put off still stands for its
  task. And the archive of its task leaves it where it is.

  ## Pull requests

  A row of kind `pull_request` is the pull request of a task, on
  github.com. It has the task as its `session_id`, 0 as its `seq` and the
  address as its `title`, without what follows the number
  (`Joseph.Workspaces.github_pull_request/1`). A pull request that
  several tasks reported has a row for each, and they are one thing: it
  is listed and counted once, GitHub is asked about it once, and
  `needs_you` and the Now button change all of its rows. A task that
  reports it afterwards lists it as new.

  `pull_requests/3` asks GitHub about each
  (`Joseph.Workspaces.pull_request_review/1`) and keeps the answer in
  `state` and the hash of the head commit it is about in `head`, both from
  one call: the watch asks about a new one within a minute and about all of
  them every five. A merged or closed one is settled (`merged`, `closed`).
  No answer changes nothing.

  `list/1` shows one once GitHub has answered and a task that reported it
  has ended, and not while a question stands for it. A draft, and one
  whose checks still run, is under Later with no date, and so not counted.

  ## What the user asks for from a row

  The server merges no pull request and resumes no messages because a
  button in the list was pressed. The button sends Joseph the request in
  words (`request/2`), as if the user had typed it, and Joseph acts on it.
  Those words are the action, addresses, commits and IDs, and no name that
  an agent chose.

  The row is hidden while the message is on its way, and then while Joseph
  or the task acts on it: for an hour with a pull request to merge or to
  mend, and ten minutes with anything else. If nothing has come of it by
  then, the row is back and says when it was asked for (`:requested`). It
  is back at once when the message never reached whom it was for, or when
  Joseph has it and the checks of a pull request to be merged have failed.
  A new commit, a new pause or a new question is another version, and its
  row is there at once. What the user types about a pull request or a
  paused exchange (`remark/2`) is a decision like the buttons, so that
  "Do not merge this" and "Merge it" are never both on their way.
  """

  import Ecto.Query

  alias Joseph.Needs.Decision
  alias Joseph.Needs.Need
  alias Joseph.Projects
  alias Joseph.Replies
  alias Joseph.Repo
  alias Joseph.Schedules.Zone
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  @title_length 80
  @default_title_length 60
  # The most characters a condition in words or a default may have.
  @words_length 200
  # The questions of Joseph's own the list holds for now, at most.
  @limit 12
  @lapse_days 7
  # When a row in Later with no date is looked at again, and the age from
  # which Joseph is reminded of a row in the list, once in `@remind_days`.
  @look_again_days 14
  @remind_days 7
  # The event that marks each thing a task can need, where its type is not
  # the mark's own name.
  @marks %{
    "peer_no_reply" => "peer_wait_over",
    "message_unconfirmed" => "input_unconfirmed",
    "message_waiting" => "input_waiting"
  }
  # The ways a task stops that a question of Joseph's can be about.
  @stops ["stopped_without_report", "turn_failed", "peer_no_reply"]
  # A prompt in a terminal and a message that is held need the user's own
  # hands, so a reply to the task does not hide them, and no question does.
  @hands ["blocked", "message_unconfirmed", "message_waiting"]
  @ended ~w(completed failed cancelled archived)
  # What a task's mark says of itself and not of its messages with others.
  @no_trouble [nil, "awaiting_peer", "waiting"]
  # The ways an input ends without reaching whom it was for.
  @lost ["input_cancelled", "input_dropped", "input_undelivered"]
  # What a row has that is in the list and not in Later.
  @in_list [until: nil, until_task: nil, until_pr: nil, until_words: nil]

  @later_shape "later must be an object with at, task, pr or when, which say what brings " <>
                 "the row back."

  ## Titles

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
  Writes what `event`, of `session`, changes in the tables, in the
  caller's transaction. An event that changes nothing is passed over.
  """
  def project(%Event{} = event, session) do
    decided(event)
    write(event, session)
  end

  # What the user decided from a row goes with the input that carries it,
  # to Joseph or to a task: `Joseph.Needs.Decision` has the whole of it. An
  # answer to a question is written down with the question, below.
  defp decided(%Event{
         type: "input_queued",
         sender: "user",
         session_id: id,
         payload: %{"decision" => %{"action" => action} = decision, "input_seq" => input},
         inserted_at: at
       })
       when action != "answer",
       do: Decision.claim(decision, id, input, at || DateTime.utc_now())

  defp decided(%Event{type: type, session_id: id, payload: %{"input_seq" => input}} = event)
       when is_integer(input) and type in ["input_delivered" | @lost] do
    at = event.inserted_at || DateTime.utc_now()

    if type == "input_delivered",
      do: Decision.deliver(id, input, at),
      else: Enum.each(Decision.lose(id, input, at), &reopen(&1, at))
  end

  defp decided(_event), do: :ok

  # The user's answer never reached Joseph, so its question is open again,
  # unless it would be over by now had it been open all the while: Joseph
  # has asked again in its place or taken it back, or the task it waited
  # for has gone on or is archived.
  defp reopen(%Decision{subject: "question:" <> asked_in, version: seq}, at) do
    query = from n in Need, where: n.session_id == ^asked_in and n.seq == ^String.to_integer(seq)

    with %Need{settled_how: how} = need when how in ["answered", "replied"] <- Repo.one(query) do
      settle(query, nil, nil)

      case successor(need) do
        nil ->
          # One from before the update names no reference to compare.
          if need.waits and stood_for(message(need)) != [], do: carry(need, at)
          task = need.task_id && Repo.get(Session, need.task_id)
          if match?(%{status: "archived"}, task), do: settle(listed(open(need)), "task", at)

        %Event{payload: payload} ->
          settle(open(need), if(asks?(payload), do: "replaced", else: "withdrawn"), at)
      end
    end
  end

  defp reopen(_decision, _at), do: :ok

  # The message of Joseph's that names the question of `need` as the one it
  # replaces.
  defp successor(%Need{session_id: id, seq: seq}) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^id and e.seq > ^seq and e.type == "user_notified" and
            fragment("json_extract(?, '$.replaces')", e.payload) == ^seq,
        order_by: e.seq,
        limit: 1
    )
  end

  defp asks?(payload), do: match?([_ | _], payload["reactions"])

  defp write(
         %Event{type: "user_notified", session_id: id, seq: seq, payload: payload} = event,
         %Session{kind: "coordinator"}
       ) do
    asks? = asks?(payload)
    at = event.inserted_at || DateTime.utc_now()

    with old when is_integer(old) <- payload["replaces"] do
      settle(open(id, old), if(asks?, do: "replaced", else: "withdrawn"), at)
    end

    if asks? do
      later = sent_later(payload)
      # A question that is sent straight to Later waits for no task.
      waiting = if later == %{}, do: waiting(payload), else: []
      task = List.first(tasks(waiting ++ tied_ids(payload)))
      replace_waiting(waiting, at)

      Repo.insert!(
        struct!(
          %Need{
            session_id: id,
            seq: seq,
            title:
              if(is_binary(payload["title"]), do: payload["title"]) ||
                default_title(payload["message"]),
            task_id: task && task.id,
            waits: waiting != [],
            default: later["default"],
            inserted_at: at
          },
          in_later(later)
        ),
        on_conflict: :nothing
      )
    end

    :ok
  end

  defp write(
         %Event{type: "input_queued", sender: "user", session_id: id, payload: payload} = event,
         %Session{kind: "coordinator"}
       ) do
    at = event.inserted_at || DateTime.utc_now()

    case payload do
      %{"reaction" => %{"message" => seq, "emoji" => emoji} = reaction} when is_integer(seq) ->
        answer({id, seq}, event, at, "answered", reaction["label"] || emoji, emoji)

      %{"reply_to" => %{"message" => seq} = reply} when is_integer(seq) ->
        chosen = if is_binary(reply["chosen"]), do: reply["chosen"]
        how = if chosen, do: "answered", else: "replied"
        text = payload["text"] || payload["body"]
        answer({asked_in(reply, id), seq}, event, at, how, said(text, chosen), chosen)

      _other ->
        :ok
    end

    :ok
  end

  defp write(
         %Event{type: "status_changed", session_id: id, payload: payload} = event,
         %Session{kind: kind}
       )
       when kind != "coordinator" do
    at = event.inserted_at || DateTime.utc_now()
    if payload["from"] == "waiting_input", do: carried_on(id, at)

    # The archive takes the questions about the task off the list. One in
    # Later stays, and comes back as it would have.
    if payload["to"] == "archived", do: settle(where(listed(), [n], n.task_id == ^id), "task", at)

    :ok
  end

  # A task that asks again has dropped the question it had open.
  defp write(%Event{type: "input_requested", session_id: id} = event, %Session{kind: kind})
       when kind != "coordinator" do
    carried_on(id, event.inserted_at || DateTime.utc_now())
    :ok
  end

  # The task's pull request, which is the newest address it reported,
  # kept without what follows the number. One on another host has no row.
  defp write(
         %Event{type: "pr_recorded", session_id: id, payload: %{"pr_url" => url}} = event,
         %Session{kind: kind}
       )
       when kind != "coordinator" do
    at = event.inserted_at || DateTime.utc_now()

    fresh =
      [settled_at: nil, settled_how: nil, answer: nil, state: nil, head: nil, back_at: nil] ++
        @in_list

    case Joseph.Workspaces.github_pull_request(url) do
      nil ->
        settle(open(id, 0), "replaced", at)

      url ->
        Repo.insert!(
          %Need{kind: "pull_request", session_id: id, seq: 0, title: url, inserted_at: at},
          on_conflict: [set: [title: url, inserted_at: at] ++ fresh],
          conflict_target: [:session_id, :seq]
        )
    end

    :ok
  end

  defp write(_event, _session), do: :ok

  # Settles the question an input answers, if it is open, and writes the
  # answer down as a decision, also when the input came with no reference.
  defp answer({asked_in, seq}, event, at, how, answer, chosen) do
    with {1, _} <- settle(open(asked_in, seq), how, at, answer, chosen) do
      subject = "question:" <> asked_in
      ref = Decision.ref(subject, seq, Decision.count(subject, seq))
      decision = %{"action" => "answer", "refs" => [ref]}
      Decision.claim(decision, event.session_id, event.payload["input_seq"], at)
    end
  end

  # A new question takes the place of each earlier one that waits for the
  # answer of one of the same tasks, whichever of its tasks that is. The
  # row keeps only the first, so the others are read from the message.
  defp replace_waiting([], _at), do: :ok

  defp replace_waiting(waiting, at) do
    replaced =
      for need <- Repo.all(from n in open(), where: n.waits),
          Enum.any?(waiting(message(need)), &(&1 in waiting)),
          do: need.id

    settle(where(open(), [n], n.id in ^replaced), "replaced", at)
  end

  # The question of the task `id` is over: so are the questions that
  # waited for its answer, or they wait for the next of their tasks.
  defp carried_on(id, at) do
    for need <- Repo.all(from n in open(), where: n.task_id == ^id and n.waits),
        do: carry(need, at)
  end

  defp carry(need, at) do
    case waiting(message(need)) do
      [] -> settle(open(need), "task", at)
      [task | _] -> Repo.update_all(open(need), set: [task_id: task])
    end
  end

  # The payload of the message a question is.
  defp message(need) do
    case Sessions.get_event(need.session_id, need.seq) do
      %Event{payload: payload} -> payload
      nil -> %{}
    end
  end

  # The IDs of the tasks a question stands for whose own question is still
  # the one it was asked about.
  defp waiting(payload) do
    for %{subject: "task:" <> id, version: version} <- stood_for(payload),
        task = Repo.get(Session, id),
        asked = Sessions.open_question(task),
        to_string(asked.seq) == version,
        do: id
  end

  @doc """
  What an answer to the message with this payload decides, in words for
  Joseph: the commit of each pull request it stands for and the number of
  each pause, as they were when it was asked. The answer can be read long
  after it was given, when the pull request has other commits or the
  exchange has paused again, and nothing else in it says what it was about.
  A task needs no words, as Joseph is told of its next question.
  """
  def decides(payload) do
    Enum.flat_map(stood_for(payload), fn
      %{version: "none"} -> []
      %{subject: "pr:" <> url, version: head} -> ["pull request #{url} at commit #{head}"]
      %{subject: "chain:" <> ref, version: pause} -> ["chain #{ref}, pause #{pause}"]
      _task -> []
    end)
  end

  defp tasks([]), do: []

  defp tasks(ids) do
    found = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
    for id <- ids, task = found[id], do: task
  end

  # What a question stands for, as it was when Joseph asked: the parts of
  # each reference in its message.
  defp stood_for(payload) do
    for ref <- List.wrap(payload["stands_for"]), parsed = Decision.parse(ref), do: parsed
  end

  # The tasks a question is about, in the order Joseph named them. Tasks
  # the server worked out from the turn (`tasks_source`) tie nothing to it,
  # because a question asked in a turn that answers a task's report need
  # not be about that task.
  defp named_ids(%{"tasks_source" => "turn"}), do: []

  defp named_ids(payload),
    do: payload["tasks"] |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.uniq()

  # Those, and the ones it stands for, each once.
  defp tied_ids(payload) do
    stood_for = for %{subject: "task:" <> id} <- stood_for(payload), do: id
    Enum.uniq(named_ids(payload) ++ stood_for)
  end

  # What a question was sent straight to Later with: `later` and `default`
  # as Joseph gave them, or an empty map for one that went into the list.
  defp sent_later(%{"later" => %{} = later}), do: later
  defp sent_later(_payload), do: %{}

  # The conversation a reply's question was asked in: an earlier one when
  # the reply names it, or the one the reply is sent to.
  defp asked_in(%{"session" => session}, _id) when is_binary(session), do: session
  defp asked_in(_reply, id), do: id

  # What a reply said, for the row: the words of a button as they are, its
  # emoji when it has none, and the opening of anything typed.
  defp said(text, chosen) when is_binary(text) and is_binary(chosen) do
    case text |> String.replace_prefix(chosen, "") |> String.trim() do
      "" -> chosen
      words -> Replies.snippet(words)
    end
  end

  defp said(text, _chosen) when is_binary(text), do: Replies.snippet(text)
  defp said(_text, chosen), do: chosen

  # The rows that are not settled: all of them, one row, one message's,
  # those in the list and not in Later, and each kind.
  defp open, do: from(n in Need, where: is_nil(n.settled_at))
  defp open(%Need{id: id}), do: where(open(), [n], n.id == ^id)

  defp open(session_id, seq),
    do: where(open(), [n], n.session_id == ^session_id and n.seq == ^seq)

  defp listed(query \\ open()), do: where(query, [n], is_nil(n.until))
  defp questions, do: where(open(), [n], n.kind == "question")
  defp pulls, do: where(open(), [n], n.kind == "pull_request")

  # The open rows that are one thing with `need`. A pull request has a row
  # for each task that reported it, and what is done to one is done to all.
  defp same(%Need{kind: "pull_request", title: url}), do: where(pulls(), [n], n.title == ^url)
  defp same(%Need{} = need), do: open(need)

  defp settle(query, how, at, answer \\ nil, chosen \\ nil) do
    Repo.update_all(query,
      set: [settled_at: at, settled_how: how, answer: answer, chosen: chosen]
    )
  end

  # Brings the rows of `query` back from Later, and returns those it
  # brought back.
  defp bring_back(query, at) do
    {_count, back} = Repo.update_all(select(query, [n], n), set: @in_list ++ [back_at: at])
    back
  end

  @doc "The topic a page follows to hear of a change that no session event tells it of."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, "needs")

  # `closed` has the messages, as `{session_id, seq}`, whose questions closed.
  defp changed(closed \\ []),
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, "needs", {:needs_changed, closed})

  ## One decision

  @doc """
  Whether an input the user sends to `session`, Joseph's, may still answer
  the question it names. `attrs` are the input's, as
  `Joseph.Sessions.send_input/2` takes them. The session server asks in
  the transaction that queues the input, so of two answers sent at once
  the second finds the question settled.

  An input sent from a row, or by a button under a question in the
  conversation, has a `:decision` too: the `:action` and the `:refs` of
  the rows it is about (`Joseph.Needs.Decision`). It is taken only while
  the list has each of them exactly so, the row still offers the action,
  and `session` is where it belongs. This holds for a task as well as for
  Joseph. With `:whole` it is about every pull request that the action
  suits, so it is taken only while `refs` are all of those.

  A button (`:reaction`) that came with no reference was drawn by a page
  from before there were any. It is taken while its question is open and
  was never answered. A reply to a question of an earlier conversation
  (`:reply_to` with a `:session`) is taken while its question is open.
  Anything else is `:ok`: a message that names no question, a button of a
  message from before the list was kept, and a reply in the conversation
  in use, which is read as a message when its question is settled.

  Returns `:ok`, `{:error, :question_settled}` or
  `{:error, :decision_changed}`.
  """
  def admit(%Session{} = session, "user", %{decision: decision}) do
    with %{action: action, refs: [_ | _] = refs} <- decision,
         list = list(),
         rows = Map.new(list, &{&1.decision, &1}),
         true <- Enum.all?(refs, &takes?(rows[&1], action, session)),
         true <- decision[:whole] != true or whole?(refs, list, action) do
      :ok
    else
      _ -> {:error, :decision_changed}
    end
  end

  def admit(%Session{kind: "coordinator", id: id}, "user", attrs) when is_map(attrs) do
    case attrs do
      %{reaction: %{message: seq}} when is_integer(seq) ->
        cond do
          settled?(id, seq) -> {:error, :question_settled}
          Decision.count("question:" <> id, seq) > 0 -> {:error, :decision_changed}
          true -> :ok
        end

      %{reply_to: %{session: asked_in, message: seq}}
      when is_binary(asked_in) and asked_in != id ->
        cond do
          not open?(asked_in, seq) -> {:error, :question_settled}
          attrs.reply_to[:chosen] == nil -> :ok
          Decision.count("question:" <> asked_in, seq) > 0 -> {:error, :decision_changed}
          true -> :ok
        end

      _other ->
        :ok
    end
  end

  def admit(_session, _sender, _attrs), do: :ok

  defp whole?(refs, list, action),
    do: Enum.sort(refs) == list |> together(action) |> Enum.map(& &1.decision) |> Enum.sort()

  @doc """
  The pull requests among `rows` that `action` is about when it is asked
  of all of them at once: those that passed their checks for `"merge"`, and
  otherwise every one that is not in Later.
  """
  def together(rows, action) do
    for %{kind: :pull_request, later: nil} = row <- rows,
        action != "merge" or row.state == "passed",
        do: row
  end

  defp takes?(nil, _action, _session), do: false

  defp takes?(row, action, session) do
    # Only a task's own row speaks to the task. The rest goes to Joseph.
    for_task? = row.kind == :task and row.chain == nil

    allowed?(row, action) and
      if(for_task?, do: row.task.id == session.id, else: session.kind == "coordinator")
  end

  @doc """
  Whether `row`, of `list/1`, offers `action`:

    * `"answer"`, a question of Joseph's;
    * `"merge"`, a pull request that can be merged as far as GitHub has
      said, and `"fix"`, one whose checks failed;
    * `"resume"` and `"end"`, the paused messages between two tasks;
    * `"reply"`, a task, and `"carry_on"`, one whose turn failed;
    * `"remark"`, a pull request or paused messages, for something else
      the user has to say about it.
  """
  def allowed?(%{kind: :question}, action), do: action == "answer"

  def allowed?(%{kind: :pull_request} = row, action) do
    case action do
      "merge" -> row.later == nil and row.state in ["passed", "open"]
      "fix" -> row.later == nil and row.state == "failed"
      _other -> action == "remark"
    end
  end

  def allowed?(%{chain: %{}}, action), do: action in ["resume", "end", "remark"]
  def allowed?(%{asked: nil, task: %{attention: "turn_failed"}}, "carry_on"), do: true
  def allowed?(%{kind: :task}, action), do: action == "reply"

  @doc "Puts the decision an input carries, if any, in the payload of its event."
  def payload(payload, %{decision: %{action: action, refs: refs}}),
    do: Map.put(payload, :decision, %{action: action, refs: refs})

  def payload(payload, _attrs), do: payload

  defp settled?(session_id, seq) do
    Repo.exists?(
      from n in Need,
        where: n.session_id == ^session_id and n.seq == ^seq and not is_nil(n.settled_at)
    )
  end

  ## What Joseph gives with a question

  @doc """
  Checks what Joseph (`caller`) gave to put a question in Later: `later`,
  an object with any of `at` (a date and time on the user's clock), `task`
  (the ID of a task to wait for), `pr` (the ID of a task whose pull
  request is in the list, to wait for it to be merged or closed) and
  `when` (a condition in words), or `default`, what Joseph does when
  nobody answers. Returns `{:ok, stored}`, the map kept in the message's
  event, with `nil` for a question that stays in the list, or
  `{:error, message}`.

  A condition and a default are kept as they were given, so one that is
  longer than #{@words_length} characters is refused and never cut: Joseph
  acts on a default long after it wrote it.
  """
  def later(later, default, caller, now \\ DateTime.utc_now()) do
    with {:ok, default} <- phrase(default, "default") do
      case {object(later), default} do
        {nil, nil} ->
          {:ok, nil}

        {nil, default} ->
          {:ok, %{"until" => iso(DateTime.add(now, @lapse_days, :day)), "default" => default}}

        {%{} = later, nil} ->
          conditions(later, caller, now)

        {%{}, _default} ->
          {:error,
           "later cannot be given with default: an optional question waits in Later " <>
             "until it lapses."}

        _other ->
          {:error, @later_shape}
      end
    end
  end

  defp conditions(later, caller, now) do
    [at, task, pr] = Enum.map(~w(at task pr), &given(later[&1]))

    with {:ok, at} <- at(at, caller, now),
         {:ok, words} <- phrase(later["when"], "later.when"),
         :ok <- if(task == nil or going?(task), do: :ok, else: {:error, :task}),
         :ok <- if(pr == nil or pull_request?(pr), do: :ok, else: {:error, :pr}),
         :ok <- if(at || task || pr || words, do: :ok, else: {:error, @later_shape}) do
      at = at || DateTime.add(now, @look_again_days, :day)
      stored = %{"until" => iso(at), "task" => task, "pr" => pr, "when" => words}
      {:ok, Map.reject(stored, fn {_key, value} -> value == nil end)}
    else
      {:error, :task} -> {:error, "later.task is not a task that is still going."}
      {:error, :pr} -> {:error, "later.pr is not a task with a pull request in the list."}
      error -> error
    end
  end

  # An argument an agent left empty is one it did not give.
  defp given(text) when is_binary(text), do: if(String.trim(text) == "", do: nil, else: text)
  defp given(other), do: other

  # An object that an agent wrote as JSON text is still that object.
  defp object(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = object} -> object
      _ -> given(text)
    end
  end

  defp object(other), do: other

  # A condition or a default as Joseph gave it, on one line and without
  # the "when" or "then" that the row puts before it.
  defp phrase(nil, _name), do: {:ok, nil}

  defp phrase(text, name) when is_binary(text) do
    text = text |> String.split() |> Enum.join(" ") |> String.replace(~r/\A(when|then) /i, "")

    cond do
      text == "" ->
        {:ok, nil}

      String.length(text) > @words_length ->
        {:error,
         "#{name} is #{String.length(text)} characters and may have #{@words_length} at " <>
           "most. Say it in fewer words, and put the rest in the message."}

      true ->
        {:ok, text}
    end
  end

  defp phrase(_other, name), do: {:error, "#{name} must be text."}

  defp at(nil, _caller, _now), do: {:ok, nil}

  defp at(text, caller, now) do
    with true <- is_binary(text),
         {:ok, naive} <- NaiveDateTime.from_iso8601(text <> ":00"),
         [at | _] <- Zone.instants(naive, zone(caller)),
         :gt <- DateTime.compare(at, now) do
      {:ok, at}
    else
      _ ->
        {:error, "later.at must be a time to come on the user's clock, such as 2027-01-04T09:00."}
    end
  end

  defp zone(caller), do: caller |> Zone.of_user() |> elem(0)

  defp uuid?(id), do: is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id))

  defp going?(id) do
    match?(
      %Session{kind: kind, status: status} when kind != "coordinator" and status not in @ended,
      uuid?(id) && Repo.get(Session, id)
    )
  end

  defp pull_request?(id), do: uuid?(id) and Repo.exists?(where(pulls(), session_id: ^id))

  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # The columns of a row in Later, from what `later/4` stored.
  defp in_later(stored) do
    until =
      with text when is_binary(text) <- stored["until"],
           {:ok, at, _offset} <- DateTime.from_iso8601(text) do
        %{at | microsecond: {0, 6}}
      else
        _ -> nil
      end

    [
      until: until,
      until_task: stored["task"],
      until_pr: stored["pr"],
      until_words: stored["when"]
    ]
  end

  @doc """
  Whether Joseph (`caller`) may send one more question that stays in the
  list, which stands for `refs` (`stands_for/2`), in place of its message
  `replaces`. The list holds #{@limit} of Joseph's own at most: those in
  Later and those a task waits for are not counted. Returns `:ok`, or
  `{:error, message}` with the #{@limit}.
  """
  def room(%Session{id: id} = caller, refs, replaces) do
    own =
      from(n in listed(questions()), where: not n.waits, order_by: n.inserted_at)
      |> Repo.all()
      |> Enum.reject(&(&1.session_id == id and &1.seq == replaces))

    if length(own) < @limit or waiting(%{"stands_for" => refs}) != [] do
      :ok
    else
      {:error,
       "The user's Needs you list holds #{@limit} questions of yours, which is the most, so " <>
         "nothing was sent. Settle one that is over (needs_you with id and settle), put " <>
         "two together in one message (replaces), or send this one with later. The " <>
         "#{@limit}:\n" <> lines(own, caller)}
    end
  end

  ## What Joseph reads and changes

  @doc """
  The `needs_you` tool, for Joseph (`caller`), with the tool's arguments.
  With none it gives the list: Joseph's questions that are open, those in
  Later and those that lapsed in the last #{@look_again_days} days, from
  every conversation, and the pull requests of tasks, oldest first, with
  the times on the user's clock. With `id` and `settle`, a few words on
  how it ended, it closes a question or a pull request. With `id` and
  `later`, as `later/4` takes it or the word `now`, it moves one to Later
  or back. An argument that is empty counts as not given. Returns
  `{:ok, list}`, the list as it then stands, or `{:error, message}`.
  """
  def needs_you(%Session{kind: "coordinator"} = caller, args, now \\ DateTime.utc_now())
      when is_map(args) do
    [id, settle, later] = Enum.map(~w(id settle later), &given(args[&1]))

    result =
      cond do
        {id, settle, later} == {nil, nil, nil} ->
          :ok

        id == nil ->
          {:error, "settle and later need the id of a row, as the list gives it."}

        need = find(id) ->
          alter(need, settle, later, caller, now)

        true ->
          {:error, "No open question or pull request has that id."}
      end

    case result do
      :ok -> {:ok, report(caller, now)}
      {:error, message} -> {:error, message <> " Nothing was changed."}
    end
  end

  defp alter(_need, nil, nil, _caller, _now), do: {:error, "Give settle or later with the id."}

  defp alter(need, settle, nil, _caller, now) when is_binary(settle) do
    settle(same(need), "settled", now, Replies.snippet(settle))
    changed([{need.session_id, need.seq}])
  end

  defp alter(_need, settle, _later, _caller, _now) when settle != nil,
    do: {:error, "Give settle, as text, or later, and not both."}

  defp alter(%Need{default: default}, nil, _later, _caller, _now) when default != nil,
    do: {:error, "An optional question cannot be moved: it lapses by itself."}

  defp alter(need, nil, later, caller, now) do
    if is_binary(later) and String.downcase(String.trim(later)) == "now" do
      bring_back(where(same(need), [n], not is_nil(n.until)), now)
      changed()
    else
      with {:ok, stored} <- later(later, nil, caller, now) do
        Repo.update_all(same(need), set: in_later(stored))
        changed()
      end
    end
  end

  # The open row with the ID the list gives it: `q-` or `p-` and its own.
  defp find(<<kind, "-", id::binary>>) when kind in ~c"qp" do
    with {:ok, id} <- Ecto.UUID.cast(id), %Need{settled_at: nil} = need <- Repo.get(Need, id) do
      need
    else
      _ -> nil
    end
  end

  defp find(_other), do: nil

  defp report(caller, now) do
    since = DateTime.add(now, -@look_again_days, :day)

    Repo.all(
      from n in Need,
        where: is_nil(n.settled_at) or (n.settled_how == "lapsed" and n.settled_at > ^since),
        order_by: n.inserted_at
    )
    |> newest_of_each()
    |> case do
      [] -> "The user's Needs you list holds no question of yours and no pull request."
      needs -> lines(needs, caller)
    end
  end

  # A pull request that several tasks reported is one line, with the row
  # of the task that reported it last.
  defp newest_of_each(needs) do
    needs
    |> Enum.reverse()
    |> Enum.uniq_by(&if(&1.kind == "pull_request", do: &1.title, else: &1.id))
    |> Enum.reverse()
  end

  # The rows as Joseph reads them, one to a line, with the times as the
  # clock of the user of `session` shows them.
  defp lines(needs, session) do
    zone = zone(session)
    Enum.map_join(needs, "\n", &line(&1, zone))
  end

  defp line(%Need{} = need, zone) do
    clock = &Zone.describe(&1, zone).local

    notes =
      [
        "#{if(need.kind == "question", do: "asked", else: "since")} " <>
          Calendar.strftime(Zone.local(need.inserted_at, zone), "%-d %b %Y"),
        need.task_id && "about task #{need.task_id}",
        need.settled_how == "lapsed" && "lapsed #{clock.(need.settled_at)}",
        need.until && is_nil(need.default) && "in Later until #{clock.(need.until)}",
        need.until_task && "or until task #{need.until_task} ends",
        need.until_pr && "or until the pull request of task #{need.until_pr} is merged or closed",
        need.until_words && "or when #{need.until_words}",
        is_nil(need.settled_at) && need.default && "lapses #{clock.(need.until)}",
        need.default && "then #{need.default}"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(", ")

    Joseph.Secrets.masked("- #{name(need)} (#{notes})")
  end

  defp name(%Need{kind: "pull_request"} = need) do
    "p-#{need.id}: pull request #{need.title} of task #{need.session_id}, " <>
      "GitHub says #{need.state || "nothing yet"}"
  end

  defp name(need), do: "q-#{need.id}: #{need.title}"

  # A message from the server to `joseph`, the conversation in use, about
  # `needs`. Returns whether it was queued. A `key` that was used before
  # queues nothing more.
  defp tell(_joseph, [], _key, _text), do: true

  defp tell(%Session{id: id} = joseph, needs, key, text) do
    match?(
      {:ok, _input},
      Sessions.send_input(id, %{
        body: text <> lines(needs, joseph),
        sender: "server",
        idempotency_key: key
      })
    )
  end

  @doc """
  Tells `joseph`, a conversation of Joseph's that has just started, of the
  open questions that earlier conversations left in the list.
  """
  def hand_over(%Session{kind: "coordinator", id: id} = joseph) do
    left = Repo.all(from n in questions(), where: n.session_id != ^id, order_by: n.inserted_at)

    tell(joseph, left, "needs-open:#{id}", """
    Earlier conversations left these questions of yours in the user's Needs you list. \
    They are still yours to settle or move, with needs_you:
    """)
  end

  ## What the user says

  @doc """
  Brings the row `id` back from Later because the user says its condition
  has come about (the row's Now button). An optional question stays.
  Returns `:ok`, or `:error` for a row that is not waiting in Later.
  """
  def now(id, at \\ DateTime.utc_now()) do
    with %Need{default: nil} = need <- find(id),
         [_ | _] <- bring_back(where(same(need), [n], not is_nil(n.until)), at) do
      changed()
    else
      _ -> :error
    end
  end

  ## The timed look

  @doc """
  The timed look at the list, at `now`:

    * an optional question that is due has lapsed, and Joseph is told to
      go on with its default;
    * any other row in Later that is due is back in the list, and the
      user is notified with `notify` (`Joseph.Push.notify/2`) of each
      that `list/1` then has outside Later, by the title it has there.
      GitHub is asked first about a pull request that is due, so that
      one merged meanwhile goes and is not announced;
    * a row that is hidden because of what the user decided is back once
      whoever was given it has had long enough, so the pages are told to
      read the list again. That goes for the row of a task whose question
      Joseph did not pass the answer on to, too;
    * once in #{@remind_days} days Joseph is told of the questions that
      have been in the list for more than #{@look_again_days} days.
  """
  def check(now \\ DateTime.utc_now(), notify \\ &Joseph.Push.notify/2) do
    lapsed = lapse(now)
    pull_requests(now, due: true)
    back = bring_back(where(due(now), [n], is_nil(n.default)), now)

    remind(now)

    # The look comes once a minute, and one of five minutes' standing still
    # counts, as reading the list again harms nothing.
    ran_out? = Decision.ran_out?(DateTime.add(now, -300, :second), now)

    if lapsed != [] or back != [] or ran_out?,
      do: changed(Enum.map(lapsed, &{&1.session_id, &1.seq}))

    # Last, because a push waits for a service outside. A row that another
    # covers, and a pull request that still cannot be acted on, comes back
    # unannounced.
    listed = if back == [], do: [], else: for(row <- list(now), row.later == nil, do: row)

    for need <- back, row = Enum.find(listed, &(&1.id in ["q-" <> need.id, "p-" <> need.id])) do
      notify.(
        %{
          title: "Back in Needs you",
          body: Joseph.Secrets.masked(row.title),
          url: "/",
          tag: "need-#{need.id}",
          category: "message"
        },
        seen_in: ["dashboard"]
      )
    end

    :ok
  end

  # The rows in Later that are due at `now`: the date has come, the task
  # one waits for has ended, or the pull request one waits for is no
  # longer open. Nothing marks a row as due when its task ends, so a task
  # that ends in the moment the row is written is found all the same.
  defp due(now) do
    ended = from s in Session, where: s.status in @ended, select: s.id
    open_pulls = from p in pulls(), select: p.session_id

    from n in open(),
      where:
        not is_nil(n.until) and
          (n.until <= ^now or n.until_task in subquery(ended) or
             (not is_nil(n.until_pr) and n.until_pr not in subquery(open_pulls)))
  end

  # Settles the optional questions that are due, and returns those Joseph
  # was told of. A question lapses only once Joseph knows: with no
  # conversation in use nothing lapses, and one whose message could not
  # be queued is open again, for the next look.
  defp lapse(now) do
    with %Session{} = joseph <- Sessions.coordinator() do
      {_count, lapsed} =
        Repo.update_all(
          from(n in due(now), where: not is_nil(n.default), select: n),
          set: [settled_at: now, settled_how: "lapsed"]
        )

      {told, untold} =
        Enum.split_with(lapsed, fn need ->
          tell(joseph, [need], "needs-lapsed:#{need.id}", """
          Nobody answered this optional question in #{@lapse_days} days, so it has lapsed \
          and is off the user's Needs you list. Go on with its default:
          """)
        end)

      Repo.update_all(
        from(n in Need,
          where: n.id in ^Enum.map(untold, & &1.id) and n.settled_how == "lapsed"
        ),
        set: [settled_at: nil, settled_how: nil]
      )

      told
    else
      nil -> []
    end
  end

  defp remind(now) do
    reminded? =
      Repo.exists?(
        from i in Sessions.Input,
          where:
            i.sender == "server" and like(i.idempotency_key, "needs-old:%") and
              i.inserted_at > ^DateTime.add(now, -@remind_days, :day)
      )

    old = DateTime.add(now, -@look_again_days, :day)

    with false <- reminded?, %Session{id: id} = joseph <- Sessions.coordinator() do
      listed(questions())
      |> where([n], coalesce(n.back_at, n.inserted_at) < ^old)
      |> order_by([n], n.inserted_at)
      |> Repo.all()
      |> then(
        &tell(joseph, &1, "needs-old:#{id}:#{DateTime.to_unix(now)}", """
        These questions have been in the user's Needs you list for more than \
        #{@look_again_days} days. Deal with each one now with needs_you: settle it if it \
        is over, move it to Later with what will bring it back, or settle it and ask again \
        in other words:
        """)
      )
    end
  end

  @doc """
  Asks GitHub, with `ask`, about the pull requests in the list and those
  that an open question stands for: with
  `new: true` only about those it has not answered about yet, and with
  `due: true` only about those in Later that are due. Each address is
  asked about once, and the answer is for the row of every task that
  reported it. An open one keeps what GitHub said and the head commit it
  said it of, and a merged or closed one is settled. No answer
  (`:unknown`) changes nothing.

  A question that stands for one is about the commit and the checks that
  Joseph had in mind. When either has changed, or the pull request is
  merged or closed, the question is settled (`changed`), so that nobody
  answers it for something else. Joseph is told, and the pull request has
  its own row again while it is open.
  """
  def pull_requests(now \\ DateTime.utc_now(), opts \\ [], ask \\ nil) do
    ask = ask || (&Joseph.Workspaces.pull_request_review/1)

    query =
      cond do
        opts[:new] -> where(pulls(), [n], is_nil(n.state) or is_nil(n.head))
        opts[:due] -> where(due(now), [n], n.kind == "pull_request")
        true -> pulls()
      end

    urls = Repo.all(from n in query, distinct: true, select: n.title)
    stood_for = if opts[:new] || opts[:due], do: [], else: stood_for_pulls()
    urls = Enum.uniq(urls ++ stood_for)
    # Not `now`, which a caller chooses.
    began = DateTime.utc_now()

    closed =
      urls
      |> Task.async_stream(ask, max_concurrency: 4, timeout: :infinity)
      |> Enum.zip(urls)
      |> Enum.flat_map(fn {{:ok, answer}, url} -> heard(url, answer, began, now) end)

    if urls != [], do: changed(Enum.map(closed, &{&1.session_id, &1.seq}))
    tell_changed(closed)
    :ok
  end

  # The addresses that open questions stand for.
  defp stood_for_pulls do
    for need <- Repo.all(questions()),
        %{subject: "pr:" <> url} <- stood_for(message(need)),
        uniq: true,
        do: url
  end

  # Keeps what GitHub said of the pull request at `url` when it was asked at
  # `began`, and returns the questions that are over because of it.
  defp heard(_url, :unknown, _began, _now), do: []

  defp heard(url, answer, began, now) do
    {:ok, closed} =
      Repo.transaction(fn ->
        # A task that reported another address meanwhile has no row here.
        rows = where(pulls(), [n], n.title == ^url)

        case answer do
          {:open, state, head} -> Repo.update_all(rows, set: [state: state, head: head])
          gone -> settle(rows, to_string(gone), now)
        end

        # A question sent since GitHub was asked is about what it said later.
        ids =
          for need <- Repo.all(where(questions(), [n], n.inserted_at < ^began)),
              Enum.any?(stood_for(message(need)), &outdated?(&1, url, answer)),
              do: need.id

        {_count, closed} =
          Repo.update_all(from(n in open(), where: n.id in ^ids, select: n),
            set: [settled_at: now, settled_how: "changed"]
          )

        closed
      end)

    closed
  end

  # Whether what a question stands for is the pull request at `url`, and
  # that is no longer as it was when Joseph asked. Of one that GitHub said
  # nothing about then, only its end is a change.
  defp outdated?(%{subject: "pr:" <> url} = asked, url, answer) do
    case answer do
      {:open, state, head} -> asked.version not in ["none", head] or not fits?(asked, state)
      _gone -> true
    end
  end

  defp outdated?(_asked, _url, _answer), do: false

  # Whether a question about a pull request in one state still asks the
  # right thing in another. One that Joseph asked before the checks had run
  # does when they start and when they pass, as that is what it waited for.
  # Anything else GitHub says of the same commit is a change.
  defp fits?(%{state: nil}, _state), do: true
  defp fits?(%{state: state}, state), do: true

  defp fits?(%{state: was}, state),
    do: was in ["open", "pending"] and state in ["pending", "passed"]

  defp tell_changed(closed) do
    with [_ | _] <- closed, %Session{} = joseph <- Sessions.coordinator() do
      for need <- closed do
        tell(joseph, [need], "needs-changed:#{need.id}", """
        The pull request this question stands for has changed since you asked: it has new \
        commits, its checks say something else, or it was merged or closed. So the question \
        is closed, with no answer, and the pull request has its own row in the user's Needs \
        you list while it is open. Ask again only if you still need a decision from the user:
        """)
      end
    end
  end

  ## What the user asks for from a row

  @doc """
  What the user's button `action` in a row says to Joseph: `{:ok, text}`,
  or `:error` for an action that one of the rows does not offer
  (`allowed?/2`). The server merges nothing and resumes nothing itself.
  The button sends Joseph the user's request and Joseph acts on it as on
  any other message.

  It goes out as the user's own words, so it is made of nothing but the
  action, addresses, commits and IDs. A task's name is an agent's text and
  stays on the page. `rows` are rows of `list/1`: one, or several pull
  requests at once.
  """
  def request(action, [_ | _] = rows) do
    with true <- Enum.all?(rows, &allowed?(&1, action)),
         words when is_binary(words) <- words(action, rows) do
      {:ok, words <> again(action, rows)}
    else
      _ -> :error
    end
  end

  def request(_action, _rows), do: :error

  defp words("merge", rows), do: "Merge #{these(rows)}#{stop(rows)}"
  defp words("fix", rows), do: "The checks failed. Have this fixed: #{these(rows)}#{stop(rows)}"
  defp words("resume", [row]), do: "Let #{about(row)} go on."
  defp words("end", [row]), do: "End #{about(row)}."
  defp words("carry_on", [_row]), do: "Please carry on from where you stopped."
  defp words(_action, _rows), do: nil

  # A list of several ends without a full stop, which would join the hash.
  defp stop([_row]), do: "."
  defp stop(_rows), do: ""

  # A row that came back says so, or the request would read as the one
  # Joseph has already had.
  defp again(action, rows) do
    asked = Enum.count(rows, &match?(%{lost: nil, action: ^action}, &1.requested))

    cond do
      asked == 0 -> ""
      match?([_], rows) -> " I asked for this before and it is still open."
      true -> "\n\nI asked for #{asked} of these before and they are still open."
    end
  end

  @doc """
  What the user typed in a row that is no question, as the message Joseph
  gets: the text after a line that says what it is about. `rows` are rows
  of `list/1`: one, or several pull requests.
  """
  def remark(rows, text), do: "About #{these(rows)}:\n\n#{text}"

  @doc """
  What a row is about in words that name it for good: an address and a
  commit, or IDs. Names are left out, since an agent chose them.
  """
  def about(%{kind: :pull_request} = row), do: "pull request #{row.url} at commit #{row.head}"

  def about(%{chain: %{} = chain}) do
    "the paused messages between tasks #{Enum.map_join(chain.tasks, " and ", & &1.id)} " <>
      "(chain #{chain.ref}, pause #{chain.pauses})"
  end

  def about(%{kind: :task, task: task}), do: "task #{task.id}"

  def about(%{kind: :question, seq: seq, conversation: number}) do
    "your question in message #{seq}" <> if(number, do: " of conversation #{number}", else: "")
  end

  defp these([row]), do: about(row)

  defp these(rows) do
    "these #{length(rows)} pull requests:\n" <>
      Enum.map_join(rows, "\n", &"- #{&1.url} at commit #{&1.head}")
  end

  # Whether what the user last decided about just this still holds, so that
  # the row has nothing to ask. A merge that Joseph was given is over when
  # GitHub says that the checks failed, and a repair when they pass.
  defp held?(%{action: "merge", given: %DateTime{}}, "failed", _now), do: false
  defp held?(%{action: "fix", given: %DateTime{}}, "passed", _now), do: false
  defp held?(decision, _state, now), do: Decision.holds?(decision, now)

  ## Reading the list

  @doc """
  How the question that is message `seq` of `session_id` was settled with
  none of its buttons: a map with `:settled_how` (`replied`, `withdrawn`,
  `replaced`, `task`, `changed`, `lapsed` or `settled`), `:settled_at` and
  `:default`, or `nil` for a question that is open or was answered with a
  button, and for a message that is none. The conversation draws such a
  message's buttons grey.
  """
  def closed(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    Repo.one(
      from n in Need,
        where:
          n.session_id == ^session_id and n.seq == ^seq and
            n.settled_how in ~w(replied withdrawn replaced task changed lapsed settled),
        select: map(n, [:settled_how, :settled_at, :default])
    )
  end

  def closed(_session_id, _seq), do: nil

  @doc """
  The decision reference of the question that is message `seq` of
  `session_id`, as its row has it, or `nil` when it is not open.
  """
  def reference(session_id, seq) do
    subject = "question:#{session_id}"
    if open?(session_id, seq), do: Decision.ref(subject, seq, Decision.count(subject, seq))
  end

  @doc "Whether message `seq` of the session `session_id` is a question still open."
  def open?(session_id, seq) when is_binary(session_id) and is_integer(seq),
    do: Repo.exists?(open(session_id, seq))

  def open?(_session_id, _seq), do: false

  @doc """
  Whether a question about the task `task_id` is open in the list. Such a
  task is not archived by the server, which would take the question off
  the list unanswered (`Joseph.Sessions.AutoArchive`). A question in Later
  does not hold the task back, because the archive leaves it there.
  """
  def open_about?(task_id) when is_binary(task_id),
    do: Repo.exists?(where(listed(), [n], n.task_id == ^task_id))

  @doc """
  How many rows of `list/1` are not in Later: the number beside the
  group's heading and, with the open permission requests, the yellow
  number.
  """
  def count, do: Enum.count(list(), &(&1.later == nil))

  @doc """
  The rows at `now`, newest first. Each is a map with:

    * `:id`, which is the row's for good (`q-` and the question's ID,
      `t-` and the task's, `c-` and the paused chain's reference, or `p-`
      and the pull request row's);
    * `:kind`, `:question`, `:task` or `:pull_request`;
    * `:title`, `:project` (a name or `nil`) and `:at`, when it was asked
      or came back from Later, or when the task last changed;
    * `:task`, the task it is about, as a session, or `nil`, and for a
      question `:tasks`, all the tasks it names or stands for;
    * `:waits`, whether a task waits for it;
    * `:decision`, the reference that a button or a text box in the row
      submits (`Joseph.Needs.Decision`), and `:requested`, `nil` or what
      the user last decided about just this, for a row that is back because
      nothing came of it: a map with `:action`, `:at`, `:given`, when it
      arrived, and `:lost`, when it turned out that it never would;
    * `:unsent`, `nil` or what the user last said about this and what was
      lost on the way: a map with `:text`, their words (`nil` for a
      button that has none), `:at` and `:outdated`, whether that was
      because the task has asked something else since;
    * for a question, `:sent_later`, whether it is in Later because
      Joseph sent it there, and not because the user put it off;
    * `:text`, the whole message, or what the task asked (`nil` for a
      task that asked nothing);
    * for a task, `:asked`, the number of its question's event or `nil`,
      and `:chain`, `nil` or the paused messages between two tasks, which
      are one row for both and stand beside what either task needs itself;
    * for a question, `:session_id` and `:seq` of the message,
      `:options` (its buttons, as `Joseph.Reactions.offered/1` gives
      them), `:conversation` (the number of the conversation it is in when
      that has ended, `nil` for the one in use) and `:settled`, `nil`
      while it is open;
    * for a pull request, `:url`, `:repo` (`owner/name`), `:number`,
      `:state`, GitHub's last word, and `:head`, the full hash of the
      commit it is about, with the task's name as the title;
    * `:later`, `nil` for a row that is not in Later and otherwise a
      map with `:until`, `:words`, `:task` and `:pr` (the name of the
      task it waits for, or whose pull request it waits for), `:default`
      and `:github`, what GitHub has to say before a pull request can be
      acted on (it then has no date).
  """
  def list(now \\ DateTime.utc_now()) do
    questions = rows(Repo.all(questions()))
    # With the questions the user has answered, while Joseph gets the answer
    # and acts on it.
    asked = questions ++ rows(answered(now))
    rows = questions ++ stopped(asked, now) ++ paused(asked, now) ++ pull_rows(asked, now)
    Enum.sort_by(rows, & &1.at, {:desc, DateTime})
  end

  @doc """
  The row of the question that is message `seq` of `session_id`, settled
  or not, as `list/1` gives it, or `nil`.
  """
  def get(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    from(n in Need, where: n.session_id == ^session_id and n.seq == ^seq)
    |> Repo.all()
    |> rows()
    |> List.first()
  end

  def get(_session_id, _seq), do: nil

  # The tasks with a row of their own.
  #
  # A task that waits has a row for its own question, unless a question of
  # Joseph's stands for that question (`stands?/4`). A task that waits with no
  # question of its own waits for a permission request, which is a card
  # of its own and is counted there: the session's process lets the task
  # carry on as soon as neither is open.
  #
  # A task that is marked as needing a look has a row, unless Joseph asked
  # about just that stop.
  defp stopped(questions, now) do
    tasks = Tasks.list_tasks(attention: true)
    taken = Decision.taken(Enum.map(tasks, &("task:" <> &1.id)))

    for task <- tasks,
        asked <- [Sessions.open_question(task)],
        subject = "task:" <> task.id,
        seq = if(asked, do: asked.seq, else: marked(task)),
        # One that was sent straight to Later waits for no task's answer,
        # also once it is back.
        standing = if(asked, do: Enum.filter(questions, & &1.waits), else: questions),
        needed?(task, asked, stands?(standing, subject, seq)),
        requested <- [taken[{subject, to_string(seq)}]],
        task.attention in @hands or not held?(requested, nil, now) do
      %{
        id: "t-" <> task.id,
        kind: :task,
        title: task.name,
        project: Projects.of(task),
        at: (asked && asked.inserted_at) || task.updated_at,
        task: task,
        waits: asked != nil,
        asked: asked && asked.seq,
        text: asked && asked.payload["question"],
        chain: nil,
        requested: requested,
        unsent: unsent(taken[subject], seq, asked && asked.inserted_at),
        decision: Decision.ref(subject, seq, count(requested)),
        later: nil
      }
    end
  end

  defp needed?(%{attention: attention}, nil, stands?),
    do: attention not in @no_trouble and not (stands? and attention in @stops)

  defp needed?(%{attention: attention}, _asked, stands?),
    do: not stands? or attention not in @no_trouble

  # The exchanges between two tasks that a limit paused, each one row.
  defp paused(questions, now) do
    paused = Joseph.Messages.paused()
    taken = Decision.taken(Enum.map(paused, &("chain:" <> &1.chain)))

    for %{chain: ref, tasks: tasks} = chain <- paused,
        subject = "chain:" <> ref,
        not stands?(questions, subject, chain.pauses),
        requested <- [taken[{subject, to_string(chain.pauses)}]],
        not held?(requested, nil, now) do
      task = Enum.find(tasks, &(&1.status != "archived"))
      title = Enum.map_join(tasks, " and ", &(&1.name || "an unnamed task"))

      %{
        id: "c-" <> ref,
        kind: :task,
        title: title,
        project: Projects.of(task),
        at: chain.at,
        task: task,
        waits: false,
        asked: nil,
        text: nil,
        chain:
          chain
          |> Map.take([:at, :reason, :purpose, :held, :tasks, :pauses])
          |> Map.merge(%{ref: ref, title: title}),
        requested: requested,
        unsent: unsent(taken[subject], chain.pauses),
        decision: Decision.ref(subject, chain.pauses, count(requested)),
        later: nil
      }
    end
  end

  defp count(nil), do: 0
  defp count(%{count: count}), do: count

  # What the user last decided about something, if it was lost on the way,
  # with the words they typed. `version` is the one the row has now. What
  # was decided about another is of interest only when it was given up for
  # the question the task asked at `asked_at`.
  defp unsent(last, version, asked_at \\ nil)

  defp unsent(%{lost: %DateTime{} = lost_at} = last, version, asked_at) do
    outdated? = last.version != to_string(version)

    if not outdated? or (asked_at != nil and DateTime.compare(lost_at, asked_at) != :lt),
      do: %{text: typed(last), at: last.at, outdated: outdated?}
  end

  defp unsent(_last, _version, _asked_at), do: nil

  defp typed(%{action: action, input: {session_id, input}})
       when action in ["answer", "reply", "remark"] do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "input_queued" and
            fragment("json_extract(?, '$.input_seq')", e.payload) == ^input,
        limit: 1
    )
    |> said_in()
  end

  defp typed(_last), do: nil

  # A remark without the line that says what it is about (`remark/2`), and
  # a button of a question by its label.
  defp said_in(%Event{payload: %{"decision" => %{"action" => "remark"}, "body" => body}}),
    do: body |> String.split(":\n\n", parts: 2) |> List.last()

  defp said_in(%Event{payload: %{"reaction" => %{} = reaction}}),
    do: reaction["label"] || reaction["emoji"]

  defp said_in(%Event{payload: payload}), do: payload["text"] || payload["body"]
  defp said_in(nil), do: nil

  # The number of the event that marks what `task` needs, which tells one
  # stop from the next.
  defp marked(%Session{attention: nil}), do: 0

  defp marked(%Session{id: id, attention: attention}) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^id and e.type == ^(@marks[attention] || attention),
        order_by: [desc: e.seq],
        limit: 1,
        select: e.seq
    ) || 0
  end

  # Whether one of Joseph's questions says that it stands for `subject`, in
  # the `version` and the `state` it has now (`stands_for` of
  # `notify_user`): one that is open, or that the user has answered, while
  # Joseph acts on the answer. A question that only mentions something
  # stands for nothing: a row too many is better than a decision nobody
  # sees. One that was sent straight to Later stands for nothing until it
  # is back.
  defp stands?(questions, subject, version, state \\ nil) do
    version = to_string(version)

    Enum.any?(questions, fn question ->
      not question.sent_later and
        Enum.any?(
          question.stands_for,
          &(&1.subject == subject and &1.version == version and fits?(&1, state))
        )
    end)
  end

  @doc """
  Checks what Joseph said a question stands for (`stands_for` of
  `notify_user`): a list with the IDs of tasks, the addresses of pull
  requests on github.com and the references of chains.

  Returns `{:ok, refs}`, a reference for each (`Joseph.Needs.Decision`)
  that has it as it is now: the question a task asked or where it stopped,
  the pause of the chain, and the head commit and state of the pull
  request, for which GitHub is asked with `ask`. The question stands for
  just that. One that GitHub has said nothing about has the version
  `none`, and keeps its own row. Or it returns `{:error, message}`, also
  for a pull request that is merged or closed.
  """
  def stands_for(given, ask \\ nil)
  def stands_for(nil, _ask), do: {:ok, []}

  def stands_for(given, ask) when is_list(given) do
    ask = ask || (&Joseph.Workspaces.pull_request_review/1)

    Enum.reduce_while(given, {:ok, []}, fn text, {:ok, refs} ->
      case subject(text, ask) do
        {:ok, ref} -> {:cont, {:ok, Enum.uniq(refs ++ [ref])}}
        {:error, message} -> {:halt, {:error, message <> " Nothing was sent."}}
      end
    end)
  end

  def stands_for(_other, _ask),
    do: {:error, "stands_for must be a list. Nothing was sent."}

  defp subject(text, ask) when is_binary(text) do
    text = String.trim(text)
    pull = Joseph.Workspaces.github_pull_request(text)

    cond do
      pull -> as_it_is(pull, ask.(pull))
      text =~ ~r/\Ac_\d{1,15}\z/ -> {:ok, Decision.ref("chain:" <> text, pauses(text))}
      uuid?(text) -> task_as_it_is(Repo.get(Session, text), text)
      true -> no_subject(text)
    end
  end

  defp subject(other, _ask), do: no_subject(other)

  defp no_subject(other) do
    {:error,
     "stands_for takes the task_id of a task, the address of a pull request on " <>
       "github.com and the reference of a chain, such as c_12, and #{inspect(other)} " <>
       "is none of them."}
  end

  defp task_as_it_is(nil, text), do: no_subject(text)

  defp task_as_it_is(task, _text) do
    asked = Sessions.open_question(task)
    {:ok, Decision.ref("task:" <> task.id, if(asked, do: asked.seq, else: marked(task)))}
  end

  defp as_it_is(url, answer) when answer in [:merged, :closed] do
    now = DateTime.utc_now()
    closed = heard(url, answer, now, now)
    changed(Enum.map(closed, &{&1.session_id, &1.seq}))

    {:error,
     "The pull request #{url} is #{answer}, so it waits for no decision: leave it out of stands_for."}
  end

  defp as_it_is(url, {:open, state, head}) do
    Repo.update_all(where(pulls(), [n], n.title == ^url), set: [state: state, head: head])
    {:ok, Decision.ref("pr:" <> url, head, 0, state)}
  end

  # With no answer from GitHub, what it said last.
  defp as_it_is(url, _unknown) do
    last =
      Repo.one(
        from n in pulls(),
          where: n.title == ^url and not is_nil(n.head) and not is_nil(n.state),
          limit: 1
      )

    {:ok,
     if(last,
       do: Decision.ref("pr:" <> url, last.head, 0, last.state),
       else: Decision.ref("pr:" <> url, "none")
     )}
  end

  # How often the chain has paused, or `none` for one that is not paused.
  defp pauses(ref) do
    Enum.find_value(Joseph.Messages.paused(), "none", &if(&1.chain == ref, do: &1.pauses))
  end

  defp rows([]), do: []

  defp rows(needs) do
    events =
      Repo.all(
        from e in Event,
          where:
            e.session_id in ^Enum.map(needs, & &1.session_id) and
              e.seq in ^Enum.map(needs, & &1.seq) and e.type == "user_notified"
      )
      |> Map.new(&{{&1.session_id, &1.seq}, &1})

    ids =
      Enum.flat_map(needs, &[&1.session_id, &1.task_id, &1.until_task, &1.until_pr]) ++
        Enum.flat_map(events, fn {_message, event} -> tied_ids(event.payload) end)

    sessions =
      Map.new(Repo.all(from s in Session, where: s.id in ^Enum.uniq(ids)), &{&1.id, &1})

    taken = Decision.taken(Enum.map(needs, &("question:" <> &1.session_id)))

    for need <- needs, event = events[{need.session_id, need.seq}] do
      task = sessions[need.task_id]
      asked_in = sessions[need.session_id]
      subject = "question:" <> need.session_id
      requested = taken[{subject, to_string(need.seq)}]

      %{
        id: "q-" <> need.id,
        kind: :question,
        title: need.title,
        project:
          Enum.find(List.wrap(event.payload["projects"]), &is_binary/1) || Projects.of(task),
        at: need.back_at || need.inserted_at,
        task: task,
        tasks: for(id <- tied_ids(event.payload), tied = sessions[id], do: tied),
        waits: need.waits,
        requested: requested,
        unsent: if(need.settled_at == nil, do: unsent(requested, need.seq)),
        decision: Decision.ref(subject, need.seq, count(requested)),
        stands_for: stood_for(event.payload),
        sent_later: need.until != nil and sent_later(event.payload) != %{},
        text: event.payload["message"],
        session_id: need.session_id,
        seq: need.seq,
        options: Joseph.Reactions.offered(event),
        conversation: if(asked_in && Session.closed?(asked_in), do: asked_in.conversation),
        settled: need.settled_at && Map.take(need, [:settled_at, :settled_how, :answer, :chosen]),
        later: later_of(need, sessions)
      }
    end
  end

  # The pull requests that no question stands for, each once: see the
  # moduledoc. The row is that of the task that reported it last, among
  # those that have ended.
  defp pull_rows(questions, now) do
    needs =
      Repo.all(
        from n in pulls(),
          where: not is_nil(n.state) and not is_nil(n.head),
          order_by: [desc: n.inserted_at]
      )

    ids = Enum.flat_map(needs, &[&1.session_id, &1.until_task, &1.until_pr])
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
    ended? = &match?(%Session{status: status} when status in @ended, sessions[&1.session_id])
    taken = Decision.taken(Enum.map(needs, &("pr:" <> &1.title)))

    for {url, same} <- Enum.group_by(needs, & &1.title),
        need = Enum.find(same, ended?),
        subject = "pr:" <> url,
        not stands?(questions, subject, need.head, need.state),
        requested <- [taken[{subject, need.head}]],
        not held?(requested, need.state, now) do
      task = sessions[need.session_id]
      [owner, repo, "pull", number] = url |> String.split("/") |> Enum.take(-4)

      %{
        id: "p-" <> need.id,
        kind: :pull_request,
        title: task.name,
        project: Projects.of(task),
        at: need.back_at || need.inserted_at,
        task: task,
        waits: false,
        text: nil,
        url: url,
        repo: "#{owner}/#{repo}",
        number: number,
        state: need.state,
        head: need.head,
        requested: requested,
        unsent: unsent(taken[subject], need.head),
        decision: Decision.ref(subject, need.head, count(requested), need.state),
        later: later_of(need, sessions)
      }
    end
  end

  # The questions whose answer still holds (`Decision.holds?/2`).
  defp answered(now) do
    messages = Decision.answered(now)

    from(n in Need,
      where:
        n.seq in ^Enum.map(messages, &elem(&1, 1)) and
          n.settled_how in ["answered", "replied"]
    )
    |> Repo.all()
    |> Enum.filter(&({&1.session_id, &1.seq} in messages))
  end

  # What a row in Later shows of what brings it back.
  defp later_of(%Need{until: nil, state: state}, _sessions) when state in ["draft", "pending"] do
    waits = if state == "draft", do: "it is no longer a draft", else: "its checks have run"
    %{until: nil, words: nil, task: nil, pr: nil, default: nil, github: waits}
  end

  defp later_of(%Need{until: nil}, _sessions), do: nil

  defp later_of(need, sessions) do
    %{
      until: need.until,
      words: need.until_words,
      task: sessions[need.until_task] && sessions[need.until_task].name,
      pr: sessions[need.until_pr] && sessions[need.until_pr].name,
      default: need.default,
      github: nil
    }
  end
end
