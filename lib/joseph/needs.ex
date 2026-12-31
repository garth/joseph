defmodule Joseph.Needs do
  @moduledoc """
  What waits for the user, as the rows of the "Needs you" group at the
  top of the task list.

  A row is one of four things:

    * a question, which is a message of Joseph's with buttons
      (`notify_user` with `reactions`);
    * a task that waits for an answer to a question of its own, or is
      marked as needing a look, read from the sessions as they stand
      (`Joseph.Tasks.list_tasks/1`);
    * the pull request of a task that has ended;
    * a paused chain of messages between two tasks
      (`Joseph.Messages.paused/0`), which the page resumes or ends by the
      number of the pause it shows. The rest of this text is not about
      chains.

  Questions and pull requests are kept in the `needs` table. A row there
  is open until it is settled, and `settled_how` says how that came
  about.

  ## Matters

  What a row puts to the user is a *matter*, and each has a key:

    * `question:<conversation>:<message>`, a question of Joseph's;
    * `task:<task>:<event>`, the question a task has open;
    * `pull:<address>@<commit>`, a pull request at one commit.

  A question of Joseph's has its own key, and with it that of the task's
  question it waits for (below) or of each open pull request whose address
  is in its text, except the one that `later.pr` says it waits for. A row
  whose keys a question has is not listed beside it. Another commit or
  another question of a task is another matter with another key.

  ## One answer

  A matter takes one answer, wherever the user gives it: with a button or
  in the box of a row, on the message itself, on the task's page or by way
  of Joseph. Its record is a `Joseph.Needs.Answer`, and a unique index on
  the key refuses a second one.

  The session server calls `admit/3` in the transaction that queues an
  input. It gives the keys the input answers, or the reason it is refused,
  and the `input_queued` event keeps them (`answers`) for `project/2`.
  `carry/2` puts into the input's text what the answer is about: the
  question for a task, and the commit of each pull request for Joseph.
  `askable/2` refuses a question of Joseph's that the user has an answer
  to on its way.

  A button is refused once its question has an answer or is over. A typed
  reply is not: it goes to Joseph as a *further reply*, which claims no
  matter, settles no row and opens none. `carry/2` writes the answer that
  came first, or how the question closed, into its `<joseph-reply-to>` line,
  and the commits the question was about after its text, so that it cannot
  pass for an approval of a newer one.

  An answer that goes to Joseph settles every open question that has one
  of its keys. An answer that goes to a task leaves the question open until
  the task goes on. Joseph may pass on to a task what the user answered:
  the record then follows the input the task is sent and keeps the user's
  words.

  An answer is `answered`, `unclear` or `closed`:

    * it becomes `unclear` when its input is cancelled, dropped, left
      undelivered or typed with no sign that it arrived. The matter is open
      again, and its row shows the words. The server never sends them again
      by itself. The user answers again, says that it arrived (`arrived/2`),
      or, while the input is held, has it sent again or dropped;
    * it is `closed` when the matter is over or has another answer. One
      that has not reached the agent when a push or a new question makes
      another matter is kept. If it is lost after that, the row of the new
      matter shows the words as said about the one before (`:earlier` in
      `list/0`), and they are no answer to the new one.

  ## The table

  Most of both tables is a projection of the logs. The session server and
  `Joseph.Sessions.CrashBudget` call `project/2` for each event as they
  insert it, in the same transaction:

    * a `user_notified` event with `reactions` adds a question;
    * a `user_notified` event with `replaces`, the number of an earlier
      message, settles that message's question (`withdrawn`, or `replaced`
      when the new message has buttons of its own);
    * an `input_queued` event with `answers` claims the matters, and the
      later events of the input say what became of it;
    * a task's events settle the questions that waited for it;
    * a `pr_recorded` event adds the task's pull request.

  The rest is in no log: what Joseph changes with `needs_you`
  (`needs_you/3`), the user's Now button (`now/2`), what the user says of
  an unclear answer, and what the timed look finds (`check/2`,
  `pull_requests/3`). Each of these writes names only rows that are still
  open, so it cannot undo an answer that arrives at the same moment.
  `subscribe/0` gives a page `{:needs_changed, messages}` after each, with
  the messages whose questions closed.

  A question that closes without an answer, for a reason Joseph does not
  know of, gets `owed` in the same write. `check/2` tells Joseph once of
  each and clears it, as soon as a conversation is in use.

  ## What a question waits for

  A question is about a task when Joseph named the task in `about`. A task
  the server only worked out from the turn ties nothing to it. Such a
  question *waits for the task's answer* (`waits`) when the task had a
  question of its own open as the message was sent
  (`Joseph.Sessions.open_question/1`), which a task that waits only for a
  permission request has not. It then lasts as long as the task's question:

    * a later question of Joseph's that waits for the same task takes its
      place (`replaced`);
    * when the task's question is over, because the task went on, asked
      something else or ended, the question is over too (`task`).

  Any other question stays until it is answered, Joseph says it is over, or
  a pull request it names has other commits or is no longer open
  (`pull_request`). The archive of the task takes it off the list (`task`).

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
  settled as `lapsed`, and Joseph is told to go on with the default.

  A question that is sent to Later waits for no task's answer and covers no
  other row until it comes back. The archive of its task leaves it where it
  is. A row whose answer is `unclear` is listed above, wherever it was.

  ## Pull requests

  A row of kind `pull_request` is the pull request of a task, on
  github.com. It has the task as its `session_id`, 0 as its `seq` and the
  address as its `title`, without what follows the number
  (`Joseph.Workspaces.github_pull_request/1`). A pull request that
  several tasks reported has a row for each, and they are one matter: it
  is listed and counted once, GitHub is asked about it once, and
  `needs_you` and the Now button change all of its rows. A task that
  reports it afterwards lists it as new.

  `pull_requests/3` asks GitHub about each
  (`Joseph.Workspaces.pull_request_review/1`) and keeps the state and the
  commit: the watch asks about a new one within a minute and about all of
  them every five. A merged or closed one is settled (`merged`, `closed`),
  and so are the questions about it. No answer changes nothing. While no
  commit is known a button about the pull request is refused, as it could
  not say what was agreed to.

  `list/0` shows one once GitHub has answered and a task that reported it
  has ended, unless a question has its key. A draft, and one whose checks
  still run, is under Later with no date, and so not counted.
  """

  import Ecto.Query

  alias Joseph.Needs.Answer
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
  @ended ~w(completed failed cancelled archived)
  # The statuses in which a task takes no answer any more, and never needs one.
  @over ~w(completed cancelled archived)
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
      Answer.close(Answer.live(question_key(id, old)))
      settle(open(id, old), if(asks?, do: "replaced", else: "withdrawn"), at)
    end

    if asks? do
      later = sent_later(payload)
      task = named_task(payload)
      shared = shared_keys(payload, task)
      # A question that is sent straight to Later waits for no task.
      waits = match?(["task:" <> _ | _], shared)
      if waits, do: settle(where(open(), [n], n.task_id == ^task.id and n.waits), "replaced", at)
      # Joseph asks again about what it has had an answer to.
      Answer.close(Answer.had(shared))

      Repo.insert!(
        struct!(
          %Need{
            session_id: id,
            seq: seq,
            title:
              if(is_binary(payload["title"]), do: payload["title"]) ||
                default_title(payload["message"]),
            task_id: task && task.id,
            waits: waits,
            keys: [question_key(id, seq) | shared],
            default: later["default"],
            inserted_at: at
          },
          in_later(later)
        ),
        on_conflict: :nothing
      )

      # The user answered at the same moment, before the question came.
      settle_answered(Answer.live(shared))
    end

    :ok
  end

  # The answer to a matter. One that Joseph has settles every question that
  # puts the matter to the user, and one that a task has does not: the
  # question is over when the task goes on, and Joseph is told.
  def project(
        %Event{type: "input_queued", session_id: id, payload: %{"answers" => %{} = about}} = event,
        session
      ) do
    at = event.inserted_at || DateTime.utc_now()
    # What was said about an earlier commit or question and may not have
    # arrived gives way to what is said now.
    Answer.close(where(before(about["keys"]), [a], a.state == "unclear"))

    Answer.claim!(about["keys"], %{
      session_id: id,
      input_seq: event.payload["input_seq"],
      words: about["words"],
      chosen: about["chosen"],
      question: about["question"],
      inserted_at: at
    })

    if session.kind == "coordinator", do: settle_answered(Answer.carried(id, about_input(event)))
    :ok
  end

  def project(%Event{type: "input_queued"}, _session), do: :ok

  # What became of an answer. One that is not known to have arrived gives
  # the matter back to the user, if there still is one, and is never sent
  # again by the server.
  def project(%Event{type: "input_" <> what, session_id: id} = event, session)
      when what in ~w(delivered requeued unconfirmed cancelled dropped undelivered) do
    carried = Answer.carried(id, about_input(event))

    case Repo.all(carried) do
      [] ->
        :ok

      _answers when what in ["delivered", "requeued"] ->
        at = if what == "delivered", do: event.inserted_at || DateTime.utc_now()
        Repo.update_all(carried, set: [state: "answered", delivered_at: at])
        if session.kind == "coordinator", do: settle_answered(carried)

      answers ->
        Repo.update_all(carried, set: [state: "unclear", delivered_at: nil])
        reopen(answers)
        gone = for answer <- answers, not stands?(answer.key), do: answer.key

        # The words outlive the commit or the question they were about: the
        # row of the one that followed shows them (`with_answer/2`).
        ended = Enum.filter(gone, &ended?/1)
        Answer.close(where(carried, [a], a.key in ^ended))
        if gone != [], do: close(gone, event.inserted_at || DateTime.utc_now())
    end

    :ok
  end

  def project(
        %Event{type: "status_changed", session_id: id, payload: payload} = event,
        %Session{kind: kind}
      )
      when kind != "coordinator" do
    at = event.inserted_at || DateTime.utc_now()
    if payload["from"] == "waiting_input", do: carried_on(id, at)

    # A task that failed may not have had the user's last answer, which is
    # then the user's to give again.
    if payload["to"] in @over, do: Answer.close(before([task_key(id, 0)]))

    # The archive takes the questions about the task off the list. One in
    # Later stays, and comes back as it would have.
    if payload["to"] == "archived", do: settle(where(listed(), [n], n.task_id == ^id), "task", at)

    :ok
  end

  # A task that asks again has dropped the question it had open.
  def project(%Event{type: "input_requested", session_id: id} = event, %Session{kind: kind})
      when kind != "coordinator" do
    carried_on(id, event.inserted_at || DateTime.utc_now())
    :ok
  end

  # The task's pull request, which is the newest address it reported,
  # kept without what follows the number. One on another host has no row.
  def project(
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

  def project(_event, _session), do: :ok

  # The question of the task `id` is over: so are the questions that
  # waited for its answer.
  defp carried_on(id, at),
    do: settle(where(open(), [n], n.task_id == ^id and n.waits), "task", at)

  ## Matters

  defp question_key(session_id, seq), do: "question:#{session_id}:#{seq}"
  defp task_key(session_id, seq), do: "task:#{session_id}:#{seq}"

  @doc "The key of a pull request at the commit GitHub gave last, or `nil` with no commit known."
  def pull_key(%{title: url, head: head}) when is_binary(head), do: "pull:#{url}@#{head}"
  def pull_key(_need), do: nil

  # The matters that a question of Joseph's puts to the user beside its own:
  # the open question of the task it is about, and the pull requests it
  # names, at the commit that is known.
  defp shared_keys(payload, task) do
    later = sent_later(payload)
    asked = if later == %{} and task, do: Sessions.open_question(task)

    pulls = for need <- named_pulls(payload["message"], later["pr"]), do: pull_key(need)

    Enum.reject([asked && task_key(task.id, asked.seq) | pulls], &is_nil/1)
  end

  # The matters that follow each other: the questions of one task, and the
  # commits of one pull request, whose keys begin alike. A question of
  # Joseph's is alone.
  defp line("task:" <> <<id::binary-size(36), ":", _seq::binary>>), do: "task:#{id}:"
  defp line("pull:" <> _ = key), do: hd(String.split(key, "@")) <> "@"
  defp line("question:" <> _), do: nil

  # The live answers to any matter in line with one of `keys`: `~` comes
  # after every character a key ends in.
  defp before(keys) do
    lines = keys |> Enum.map(&line/1) |> Enum.reject(&is_nil/1)

    in_line =
      Enum.reduce(lines, dynamic(false), fn line, found ->
        dynamic([a], ^found or (a.key >= ^line and a.key < ^(line <> "~")))
      end)

    where(Answer.live(), ^in_line)
  end

  # The open pull requests whose address is in the text of a question, each
  # once. One the question waits for (`later_pr`, a task) is left out: the
  # question is about what comes after it.
  defp named_pulls(text, later_pr \\ nil) do
    pulls = Repo.all(pulls())
    after_it = Enum.find_value(pulls, &(&1.session_id == later_pr && &1.title))

    pulls
    |> Enum.uniq_by(& &1.title)
    |> Enum.filter(&(&1.title != after_it and names?(text, &1.title)))
  end

  # Whether the matter of `key` is still there for the user to answer. One
  # answered through a question of Joseph's is, while the question is.
  defp stands?("question:" <> _ = key),
    do: Enum.any?(Repo.all(questions()), &(key in &1.keys))

  defp stands?("task:" <> <<id::binary-size(36), ":", seq::binary>>) do
    seq = String.to_integer(seq)

    match?(%Session{status: status} when status not in @over, Repo.get(Session, id)) and
      not Repo.exists?(
        from e in Event,
          where: e.session_id == ^id and e.seq > ^seq and e.type == "input_requested"
      )
  end

  defp stands?("pull:" <> _ = key), do: Enum.any?(Repo.all(pulls()), &(pull_key(&1) == key))

  # Whether nothing follows a matter that is over: its task is, or its pull
  # request was merged or closed.
  defp ended?("question:" <> _), do: true

  defp ended?("task:" <> <<id::binary-size(36), ":", _seq::binary>>),
    do: Repo.get(Session, id).status in @over

  defp ended?("pull:" <> _ = key),
    do: not Enum.any?(Repo.all(pulls()), &(line(key) == "pull:#{&1.title}@"))

  # Settles the open questions that put to the user what `answers` answer,
  # and gives them back when those are lost: a question is settled at the
  # time of its answer, which tells them from any settled another way.
  defp settle_answered(answers) do
    answers = Repo.all(where(answers, [a], a.state == "answered"))

    for need <- Repo.all(questions()), answer = Enum.find(answers, &(&1.key in need.keys)) do
      how = if answer.chosen, do: "answered", else: "replied"
      settle(open(need), how, answer.inserted_at, answer.words, answer.chosen)
    end
  end

  defp reopen(answers) do
    keys = Enum.map(answers, & &1.key)
    at = hd(answers).inserted_at

    settled =
      from n in Need, where: n.settled_at == ^at and n.settled_how in ["answered", "replied"]

    for need <- Repo.all(settled), Enum.any?(need.keys, &(&1 in keys)) do
      Repo.update_all(from(n in Need, where: n.id == ^need.id),
        set: @in_list ++ [settled_at: nil, settled_how: nil, answer: nil, chosen: nil]
      )
    end
  end

  # Settles the open questions about a matter that is over.
  defp close(keys, at) do
    for need <- Repo.all(questions()), key = Enum.find(keys, &(&1 in need.keys)) do
      how = if String.starts_with?(key, "pull:"), do: "pull_request", else: "task"
      settle(open(need), how, at)
      need
    end
  end

  defp about_input(%Event{payload: payload}), do: payload["input_seq"]

  # The task a question is about: the first that Joseph named. Tasks the
  # server worked out from the turn (`tasks_source`) tie nothing to it,
  # because a question asked in a turn that answers a task's report need
  # not be about that task.
  defp named_task(%{"tasks_source" => "turn"}), do: nil

  defp named_task(payload) do
    case payload["tasks"] |> List.wrap() |> Enum.find(&is_binary/1) do
      nil -> nil
      id -> Repo.get(Session, id)
    end
  end

  defp waits?(task), do: task != nil and Sessions.open_question(task) != nil

  # What a question was sent straight to Later with: `later` and `default`
  # as Joseph gave them, or an empty map for one that went into the list.
  defp sent_later(%{"later" => %{} = later}), do: later
  defp sent_later(_payload), do: %{}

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

  # Joseph is told of a question that closes and that it neither closed
  # itself nor has the answer to. That it is owed the notice is written
  # here, with the closing, and `tell_closed/0` pays it.
  defp settle(query, how, at, answer \\ nil, chosen \\ nil) do
    Repo.update_all(query,
      set: [
        settled_at: at,
        settled_how: how,
        answer: answer,
        chosen: chosen,
        owed: how in ["task", "pull_request", "lapsed"]
      ]
    )
  end

  # Brings the rows of `query` back from Later, and returns those it
  # brought back. The user is asked anew, so an answer from before stands
  # in the way of none.
  defp bring_back(query, at) do
    {_count, back} = Repo.update_all(select(query, [n], n), set: @in_list ++ [back_at: at])
    Answer.close(Answer.had(Enum.flat_map(back, &[pull_key(&1) | &1.keys])))
    back
  end

  @doc "The topic a page follows to hear of a change that no session event tells it of."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, "needs")

  # `closed` has the messages, as `{session_id, seq}`, whose questions closed.
  defp changed(closed \\ []),
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, "needs", {:needs_changed, closed})

  ## One answer

  @doc """
  What an input that `sender` sends to `session` answers, decided in the
  transaction that queues it. `attrs` are the input's, as
  `Joseph.Sessions.send_input/2` takes them, and name the matter:

    * to Joseph, a button (`:reaction`), a reply to a question
      (`:reply_to`), or `:pull` with the key of a pull request;
    * to a task, `:question` with the number of the question's event.

  Returns `{:ok, answers}`, which the input's event keeps and
  `project/2` reads, or `{:ok, nil}` for an input that answers nothing.
  `{:ok, %{follows: earlier}}` is a further reply: typed words about a
  question that has an answer or is over. `earlier` has the question's
  `keys`, and `answer`, the first answer's words, or `closed`, how it was
  settled without one. No event keeps it. Any other input is refused with
  `{:error, reason}`:

    * `{:answered, words}`, the matter has an answer;
    * `:unconfirmed`, it has one that was typed and not confirmed, and the
      user is still to say whether that is sent again;
    * `:question_settled`, the matter is over, or another took its place;
    * `:no_commit`, a button about a pull request of which GitHub has
      given no commit yet;
    * `{:question_open, seq, question}`, the user or Joseph writes to a task
      that waits for an answer and does not say that this is it.
  """
  def admit(session, sender, attrs) do
    with %{keys: keys} = answers <- matter(session, sender, attrs),
         nil <- taken(keys, session, sender) do
      {:ok, answers}
    else
      nil -> {:ok, nil}
      refused -> further(session, attrs, refused)
    end
  end

  # Typed words about a question of Joseph's still go to Joseph when it
  # has an answer or is over. A button of an earlier conversation's
  # question is sent as a reply too, and its choice is made once.
  defp further(%Session{kind: "coordinator", id: id}, %{reply_to: %{message: seq} = reply}, why)
       when why == :question_settled or elem(why, 0) == :answered do
    need = Repo.get_by(Need, session_id: reply[:session] || id, seq: seq, kind: "question")

    earlier =
      case why do
        {:answered, words} -> %{answer: words}
        :question_settled -> %{closed: need.settled_how}
      end

    if reply[:chosen],
      do: {:error, why},
      else: {:ok, %{follows: Map.put(earlier, :keys, need.keys)}}
  end

  defp further(_session, _attrs, why), do: {:error, why}

  # What stands in the way of an answer to `keys`. An unclear answer does
  # not, unless its input is held for the user to say what becomes of it.
  # Nor does the user's answer that Joseph has had, when it is Joseph who
  # writes to the task: that is how the answer gets there.
  defp taken(keys, session, sender) do
    in_doubt = where(before(keys), [a], a.state == "unclear")

    (Repo.all(in_doubt) ++ Repo.all(Answer.live(keys)))
    |> Enum.find_value(fn
      %{state: "unclear"} = answer ->
        if Answer.held?(answer), do: :unconfirmed

      %{session_id: from, delivered_at: %DateTime{}}
      when sender != "user" and from != session.id ->
        nil

      answer ->
        {:answered, answer.words}
    end)
  end

  defp matter(%Session{kind: "coordinator", id: id}, "user", attrs) do
    case attrs do
      %{reaction: %{message: seq} = reaction} ->
        question(id, seq, button(reaction), reaction[:emoji])

      %{reply_to: %{message: seq} = reply} ->
        question(reply[:session] || id, seq, text(attrs), reply[:chosen])

      %{pull: "pull:" <> _ = key} ->
        if stands?(key),
          do: %{keys: [key], words: said(text(attrs)), chosen: nil, question: nil},
          else: :question_settled

      _other ->
        nil
    end
  end

  defp matter(%Session{kind: "coordinator"}, _sender, _attrs), do: nil

  defp matter(%Session{id: id} = task, _sender, %{question: seq} = attrs) when is_integer(seq) do
    key = task_key(id, seq)
    open = Sessions.open_question(task)

    lost? = fn ->
      Repo.exists?(where(Answer.live(key), [a], a.state == "unclear")) and stands?(key)
    end

    if (open && open.seq == seq) || (open == nil and lost?.()) do
      asked = open || Sessions.get_event(id, seq)
      %{keys: [key], words: said(text(attrs)), chosen: nil, question: asked.payload["question"]}
    else
      :question_settled
    end
  end

  # A peer's message waits while a question is open, and the server's own
  # goes in at any time.
  defp matter(%Session{} = task, sender, attrs) do
    writes? = sender != "server" and attrs[:message_id] == nil

    with true <- writes?,
         %Event{seq: seq, payload: payload} <- unanswered(task) do
      {:question_open, seq, payload["question"]}
    else
      _ -> nil
    end
  end

  @doc """
  The question a task waits at (`Joseph.Sessions.open_question/1`), or
  `nil` when it has an answer already.
  """
  def unanswered(%Session{id: id} = task) do
    with %Event{seq: seq} = question <- Sessions.open_question(task) do
      answers = Answer.live(task_key(id, seq))
      if not Repo.exists?(where(answers, [a], a.state == "answered")), do: question
    end
  end

  # A message with buttons from before the list was kept has no row, and is
  # answered as it always was.
  defp question(session_id, seq, words, chosen) do
    need = Repo.get_by(Need, session_id: session_id, seq: seq, kind: "question")
    event = Sessions.get_event(session_id, seq)

    cond do
      need == nil or event == nil ->
        nil

      need.settled_how in ["answered", "replied"] ->
        {:answered, need.answer}

      need.settled_at != nil ->
        :question_settled

      chosen != nil and unknown_commit?(need, event.payload["message"]) ->
        :no_commit

      true ->
        text = event.payload["message"]
        %{keys: need.keys, words: said(words), chosen: chosen, question: text}
    end
  end

  # Whether a question names a pull request whose commit is still to be
  # asked for, so that a button could not say what was agreed to.
  defp unknown_commit?(need, text),
    do: Enum.any?(named_pulls(text, need.until_pr), &is_nil(&1.head))

  defp button(reaction),
    do: [reaction[:emoji], reaction[:label]] |> Enum.filter(&is_binary/1) |> Enum.join(" ")

  defp text(attrs), do: attrs[:text] || attrs[:body]

  # The user's words as they are kept and shown, which an attachment alone
  # leaves empty.
  defp said(text) when is_binary(text),
    do: if(String.trim(text) == "", do: "(attached files)", else: text)

  @doc """
  `body`, the text of an input, with what the input answers beside it: for
  Joseph the pull requests and their commits, and for a task the question,
  so that the agent can take the answer for no other. A command of the
  task's agent, which begins with a slash, goes as it is. A further reply
  also gets what came before it in its first line (`Joseph.Replies.follow/2`).
  """
  def carry(body, nil), do: body

  def carry(body, %{follows: %{keys: keys} = earlier}),
    do: body |> Joseph.Replies.follow(earlier) |> carry(%{keys: keys})

  def carry(body, %{keys: ["task:" <> _], question: question}) do
    if String.starts_with?(body, "/"),
      do: body,
      else: "This answers your question:\n\n#{quoted(question)}\n\n" <> body
  end

  def carry(body, %{keys: keys}) do
    commits =
      for "pull:" <> pull <- keys, [url, head] = String.split(pull, "@", parts: 2) do
        "\n\n(The answer is for pull request #{url} at commit #{head} and for no other commit.)"
      end

    body <> Enum.join(commits)
  end

  @doc """
  Whether the user's last reply to the same message, in the session `id`,
  said what `body` says, a further reply as `carry/2` gives it. The same
  words sent from two devices at once are then one message. A reply that
  was cancelled or did not arrive does not count.
  """
  def repeated?(id, body) do
    body = Joseph.Replies.unmarked(body)
    [line, _text] = String.split(body, ">", parts: 2)

    last =
      Repo.one(
        from i in Joseph.Sessions.Input,
          where: i.session_id == ^id and i.sender == "user",
          where: i.state in ["queued", "sent", "unconfirmed", "delivered"],
          where: fragment("substr(?, 1, ?) = ?", i.body, ^String.length(line), ^line),
          order_by: [desc: i.seq],
          limit: 1,
          select: i.body
      )

    last != nil and Joseph.Replies.unmarked(last) == body
  end

  defp quoted(text), do: text |> String.split("\n") |> Enum.map_join("\n", &"> #{&1}")

  @doc """
  Whether a message of Joseph's (its event's `payload`) may ask the user
  what it asks: `:ok`, or `{:error, message}` when the user's answer to the
  same matter is on its way to Joseph, or when it is about an ended task
  with an open pull request and does not say which pull request.
  """
  def askable(%Session{id: id}, payload) do
    task = named_task(payload)
    old = payload["replaces"]
    replaced = if is_integer(old), do: [question_key(id, old)], else: []
    keys = replaced ++ if(payload["reactions"], do: shared_keys(payload, task), else: [])

    on_its_way =
      Repo.one(from a in Answer.under_way(), where: a.key in ^keys, limit: 1)

    unnamed =
      if payload["reactions"] && task && task.status in @ended && sent_later(payload) == %{} do
        Repo.all(where(pulls(), [n], n.session_id == ^task.id))
        |> Enum.find(&(not names?(payload["message"], &1.title)))
      end

    cond do
      on_its_way ->
        {:error,
         "The user has answered this: #{on_its_way.words}. The answer is on its way to you. " <>
           "Nothing was sent."}

      unnamed ->
        {:error,
         "Task #{task.id} has the open pull request #{unnamed.title}. If you ask about it, put its " <>
           "address in the message. If not, leave the task out of about. Nothing was sent."}

      true ->
        :ok
    end
  end

  @doc """
  The user says that the unclear answer `id` did arrive. Returns `:ok`, or
  `:error` when it is no longer in doubt, or when it cannot have arrived:
  the task still waits for it.
  """
  def arrived(id, now \\ DateTime.utc_now()) do
    Repo.transaction(fn ->
      with %Answer{state: "unclear"} = answer <- Repo.get(Answer, id),
           false <- Answer.held?(answer) or waited_for?(answer) do
        carried = Answer.carried(answer.session_id, answer.input_seq)
        Repo.update_all(carried, set: [state: "answered", delivered_at: now])
        settle_answered(carried)
      else
        _ -> Repo.rollback(:settled)
      end
    end)
    |> case do
      {:ok, _} -> changed()
      {:error, _} -> :error
    end
  end

  # Whether the task that `answer` was sent to still waits at that question.
  defp waited_for?(%Answer{key: "task:" <> _ = key, session_id: id}) do
    asked = Sessions.open_question(Sessions.get_session(id))
    asked != nil and task_key(id, asked.seq) == key
  end

  defp waited_for?(_answer), do: false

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
  list, about the tasks it named (`named`) and in place of its message
  `replaces`. The list holds #{@limit} of Joseph's own at most: those in
  Later and those a task waits for are not counted. Returns `:ok`, or
  `{:error, message}` with the #{@limit}.
  """
  def room(%Session{id: id} = caller, named, replaces) do
    own =
      from(n in listed(questions()), where: not n.waits, order_by: n.inserted_at)
      |> Repo.all()
      |> Enum.reject(&(&1.session_id == id and &1.seq == replaces))

    if length(own) < @limit or waits?(named_task(%{"tasks" => named})) do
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

    * an optional question that is due has lapsed;
    * any other row in Later that is due is back in the list, and the
      user is notified with `notify` (`Joseph.Push.notify/2`) of each
      that `list/0` then has outside Later, by the title it has there.
      GitHub is asked first about a pull request that is due, so that
      one merged meanwhile goes and is not announced;
    * Joseph is told, once, of each question that closed with no answer
      and that it did not close itself;
    * once in #{@remind_days} days Joseph is told of the questions that
      have been in the list for more than #{@look_again_days} days.
  """
  def check(now \\ DateTime.utc_now(), notify \\ &Joseph.Push.notify/2) do
    lapsing = where(due(now), [n], not is_nil(n.default))
    lapsed = Repo.all(lapsing)
    settle(lapsing, "lapsed", now)
    pull_requests(now, due: true)
    back = bring_back(where(due(now), [n], is_nil(n.default)), now)
    tell_closed()
    remind(now)

    if lapsed != [] or back != [], do: changed(Enum.map(lapsed, &{&1.session_id, &1.seq}))

    # Last, because a push waits for a service outside. A row that another
    # covers, and a pull request that still cannot be acted on, comes back
    # unannounced.
    listed = if back == [], do: [], else: for(row <- list(), row.later == nil, do: row)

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

  # What Joseph is owed about the questions that closed (`settle/5`).
  defp tell_closed do
    with %Session{} = joseph <- Sessions.coordinator() do
      for need <- Repo.all(from n in Need, where: n.owed) do
        if tell(
             joseph,
             [need],
             "needs-#{need.settled_how}:#{need.id}",
             closing(need.settled_how)
           ),
           do: Repo.update_all(from(n in Need, where: n.id == ^need.id), set: [owed: false])
      end
    end
  end

  defp closing("lapsed") do
    """
    Nobody answered this optional question in #{@lapse_days} days, so it has lapsed \
    and is off the user's Needs you list. Go on with its default:
    """
  end

  defp closing("pull_request") do
    """
    The pull request this question was about has been merged or closed, or has other \
    commits now, so the question is off the user's Needs you list with no answer. Ask \
    again only if something is still to be decided:
    """
  end

  defp closing("task") do
    """
    The task this question was about no longer waits for the answer, because it was \
    answered on its own page, went on or was archived. The question is off the user's \
    Needs you list, and nothing you have to do follows from it:
    """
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
  Asks GitHub, with `ask`, about the pull requests in the list: with
  `new: true` only about those it has not answered about yet, with
  `due: true` only about those in Later that are due, and with `named`
  only about those whose address is in that text. Each address is asked
  about once, and the answer is for the row of every task that reported
  it. An open one keeps what GitHub said and the commit it said it about,
  and a merged or closed one is settled. At another commit it is another
  matter: the questions and the answers about the commit before are over.
  No answer (`:unknown`) changes nothing.
  """
  def pull_requests(now \\ DateTime.utc_now(), opts \\ [], ask \\ nil) do
    ask = ask || (&Joseph.Workspaces.pull_request_review/1)

    urls =
      cond do
        opts[:new] -> urls(where(pulls(), [n], is_nil(n.state)))
        opts[:due] -> urls(where(due(now), [n], n.kind == "pull_request"))
        text = opts[:named] -> Enum.map(named_pulls(text), & &1.title)
        true -> urls(pulls())
      end

    urls
    |> Task.async_stream(ask, max_concurrency: 4, timeout: :infinity)
    |> Enum.zip(urls)
    |> Enum.each(fn {{:ok, answer}, url} ->
      if answer != :unknown, do: Repo.transaction(fn -> reviewed(url, answer, now) end)
    end)

    if urls != [], do: changed()
    :ok
  end

  defp urls(query), do: Repo.all(from n in query, distinct: true, select: n.title)

  # What GitHub said about the pull request at `url`. A task that reported
  # another address meanwhile has no row here.
  defp reviewed(url, answer, now) do
    rows = where(pulls(), [n], n.title == ^url)
    earlier = rows |> Repo.all() |> Enum.map(&pull_key/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    key =
      case answer do
        {:open, state, head} ->
          Repo.update_all(rows, set: [state: state, head: head])
          learn(url, pull_key(%{title: url, head: head}))

        gone when gone in [:merged, :closed] ->
          for need <- unlearnt(url), do: settle(open(need), "pull_request", now)
          settle(rows, to_string(gone), now)
          Answer.close(before(["pull:#{url}@"]))
          nil
      end

    # An answer that has not arrived yet is kept, for its words.
    Answer.close(Answer.had(earlier -- [key]))
    close(earlier -- [key], now)
  end

  defp learn(url, key) do
    for need <- unlearnt(url),
        do: Repo.update_all(open(need), set: [keys: need.keys ++ [key]])

    key
  end

  # The questions that name the pull request at `url` and were asked while
  # its commit was not known. They are about the first that is.
  defp unlearnt(url) do
    for need <- Repo.all(questions()),
        not Enum.any?(need.keys, &String.starts_with?(&1, "pull:#{url}@")),
        text = message(need),
        Enum.any?(named_pulls(text, need.until_pr), &(&1.title == url)),
        do: need
  end

  defp message(need) do
    with %Event{payload: payload} <- Sessions.get_event(need.session_id, need.seq),
         do: payload["message"]
  end

  ## Reading the list

  @doc """
  How the question that is message `seq` of `session_id` was settled with
  none of its buttons: a map with `:settled_how` (`replied`, `withdrawn`,
  `replaced`, `task`, `pull_request`, `lapsed` or `settled`), `:settled_at` and
  `:default`, or `nil` for a question that is open or was answered with a
  button, and for a message that is none. The conversation draws such a
  message's buttons grey.
  """
  def closed(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    Repo.one(
      from n in Need,
        where:
          n.session_id == ^session_id and n.seq == ^seq and
            n.settled_how in [
              "replied",
              "withdrawn",
              "replaced",
              "task",
              "pull_request",
              "lapsed",
              "settled"
            ],
        select: map(n, [:settled_how, :settled_at, :default])
    )
  end

  def closed(_session_id, _seq), do: nil

  @doc """
  The answer that the question which is message `seq` of `session_id` has,
  as a `Joseph.Needs.Answer`, or `nil`.
  """
  def answer(session_id, seq), do: Repo.one(Answer.live(question_key(session_id, seq)))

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
  How many rows of `list/0` are not in Later: the number beside the
  group's heading and, with the open permission requests, the yellow
  number. A row whose answer is on its way or being acted on asks nothing
  of the user, and is not counted.
  """
  def count, do: Enum.count(list(), &(&1.later == nil and not answered?(&1)))

  @doc "Whether the user has answered `row`, one of `list/0`, as far as is known."
  def answered?(row), do: match?(%{state: "answered"}, row.answer)

  @doc """
  The rows, newest first. Each is a map with:

    * `:id`, which is the row's for good (`q-` and the question's ID,
      `t-` and the task's, `p-` and the pull request row's, or `c-` and
      the chain's);
    * `:kind`, `:question`, `:task`, `:pull_request` or `:chain`;
    * `:keys`, the matters it puts to the user, and `:answer`, `nil` or
      the answer one of them has: a map with `:id`, `:state` (`answered` or
      `unclear`), `:words`, `:chosen` (a button's emoji), `:session_id`,
      `:input_seq`, `:held`, whether the input is still held as
      unconfirmed, and `:earlier`, whether it was given to the commit or
      the question before this one and may not have arrived;
    * `:title`, `:project` (a name or `nil`) and `:at`, when it was asked
      or came back from Later, or when the task last changed;
    * `:task`, the task it is about, as a session, or `nil`;
    * `:waits`, whether a task waits for it;
    * for a question, `:sent_later`, whether it is in Later because
      Joseph sent it there, and not because the user put it off;
    * `:text`, the whole message, or what the task asked (`nil` for a
      task that asked nothing);
    * for a question, `:session_id` and `:seq` of the message,
      `:options` (its buttons, as `Joseph.Reactions.offered/1` gives
      them), `:conversation` (the number of the conversation it is in when
      that has ended, `nil` for the one in use) and `:settled`, `nil`
      while it is open (a settled one is listed until its answer has
      arrived);
    * for a task that asked, `:seq` of its question;
    * for a pull request, `:url`, `:state`, GitHub's last word, and `:head`,
      the commit that was about, with the task's name as the title;
    * for a chain, `:chain`, what `Joseph.Messages.paused/0` gives;
    * `:later`, `nil` for a row that is not in Later and otherwise a
      map with `:until`, `:words`, `:task` and `:pr` (the name of the
      task it waits for, or whose pull request it waits for), `:default`
      and `:github`, what GitHub has to say before a pull request can be
      acted on (it then has no date).
  """
  def list do
    # One view of the tables: rows from before a push must not meet the
    # answers from after it. It only reads, so it takes no write lock.
    {:ok, rows} = Repo.transaction(&read/0, mode: :deferred)
    rows
  end

  defp read do
    on_its_way =
      for "question:" <> _ = key <- Repo.all(from a in Answer.under_way(), select: a.key),
          do: String.split(key, ":")

    sent =
      Enum.flat_map(on_its_way, fn [_, id, seq] ->
        Repo.all(
          from n in Need,
            where: n.session_id == ^id and n.seq == ^seq and not is_nil(n.settled_at)
        )
      end)

    questions = rows(Repo.all(questions()) ++ sent)
    rows = questions ++ tasks(questions) ++ uncovered(questions) ++ chains()
    keys = Enum.flat_map(rows, & &1.keys)
    answers = Repo.all(where(Answer.live(), [a], a.key in ^keys or a.state == "unclear"))

    rows
    |> Enum.map(&with_answer(&1, answers))
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
  end

  # An unclear answer is what the row is about, so the row is in the list
  # wherever it was. One to the commit or the question before this one is
  # shown as that (`:earlier`), and is no answer to this one.
  defp with_answer(row, answers) do
    {found, others} = Enum.split_with(answers, &(&1.key in row.keys))
    lines = Enum.map(row.keys, &line/1) -- [nil]

    earlier = Enum.find(others, &(&1.state == "unclear" and line(&1.key) in lines))

    case Enum.find(found, &(&1.state == "unclear")) || List.first(found) || earlier do
      nil ->
        Map.put(row, :answer, nil)

      answer ->
        unclear? = answer.state == "unclear"

        shown =
          answer
          |> Map.take([:id, :state, :words, :chosen, :session_id, :input_seq])
          |> Map.put(:held, unclear? and Answer.held?(answer))
          |> Map.put(:earlier, answer == earlier)
          |> Map.put(:waited_for, unclear? and waited_for?(answer))

        Map.merge(row, %{answer: shown, later: nil})
    end
  end

  # The tasks with a row of their own. A task that is marked as needing a
  # look always has one, and one that is listed so only for its paused chain
  # has the chain's. One that waits has one for its own question,
  # unless a question of Joseph's in `questions` puts it to the user, and
  # so has one that stopped with an answer in doubt. A task that waits with
  # no question of its own waits for a permission request, which is a card
  # of its own and is counted there: the session's process lets the task
  # carry on as soon as neither is open.
  defp tasks(questions) do
    look = Tasks.list_tasks(attention: :look)

    asking =
      for task <- Tasks.list_tasks(attention: true), do: {task, Sessions.open_question(task)}

    in_doubt =
      for "task:" <> <<id::binary-size(36), ":", seq::binary>> = key <-
            Repo.all(from a in Answer.open(), where: a.state == "unclear", select: a.key),
          stands?(key),
          do: {Sessions.get_session(id), Sessions.get_event(id, String.to_integer(seq))}

    covered = Enum.flat_map(questions, & &1.keys)
    unmarked = [nil, "awaiting_peer", "waiting"]
    looked_at = for task <- look, task.attention not in unmarked, into: MapSet.new(), do: task.id

    for {task, asked} <- Enum.uniq_by(asking ++ in_doubt, fn {task, _asked} -> task.id end),
        keys = if(asked, do: [task_key(task.id, asked.seq)], else: []),
        task.id in looked_at or (keys != [] and hd(keys) not in covered) do
      %{
        id: "t-" <> task.id,
        kind: :task,
        keys: keys,
        title: task.name,
        project: Projects.of(task),
        at: (asked && asked.inserted_at) || task.updated_at,
        task: task,
        waits: asked != nil,
        seq: asked && asked.seq,
        text: asked && asked.payload["question"],
        later: nil
      }
    end
  end

  # A chain of messages between two tasks that waits to be resumed or ended.
  defp chains do
    for paused <- Joseph.Messages.paused() do
      [one, other] = paused.tasks

      %{
        id: "c-" <> paused.chain,
        kind: :chain,
        keys: [],
        title: "#{one.name} and #{other.name}",
        project: Projects.of(one),
        at: paused.at,
        task: one,
        waits: false,
        text: nil,
        chain: paused,
        later: nil
      }
    end
  end

  @doc """
  The row of the question that is message `seq` of `session_id`, settled
  or not, as `list/0` gives it, or `nil`.
  """
  def get(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    from(n in Need, where: n.session_id == ^session_id and n.seq == ^seq)
    |> Repo.all()
    |> rows()
    |> Enum.map(&with_answer(&1, Repo.all(Answer.live(&1.keys))))
    |> List.first()
  end

  def get(_session_id, _seq), do: nil

  defp rows([]), do: []

  defp rows(needs) do
    ids = Enum.flat_map(needs, &[&1.session_id, &1.task_id, &1.until_task, &1.until_pr])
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
        at: need.back_at || need.inserted_at,
        task: task,
        waits: need.waits,
        keys: need.keys,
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

  # The pull requests that no question of `questions` puts to the user, each
  # once. A question that was sent straight to Later covers none. The row
  # is that of the task that reported it last, among those that have ended.
  defp uncovered(questions) do
    needs =
      Repo.all(from n in pulls(), where: not is_nil(n.state), order_by: [desc: n.inserted_at])

    ids = Enum.flat_map(needs, &[&1.session_id, &1.until_task, &1.until_pr])
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
    ended? = &match?(%Session{status: status} when status in @ended, sessions[&1.session_id])

    questions = Enum.reject(questions, &(&1.sent_later and &1.settled == nil))

    for {url, same} <- Enum.group_by(needs, & &1.title),
        need = Enum.find(same, ended?),
        not Enum.any?(questions, &(pull_key(need) in &1.keys or names_new?(&1, need))) do
      task = sessions[need.session_id]

      %{
        id: "p-" <> need.id,
        kind: :pull_request,
        keys: List.wrap(pull_key(need)),
        title: task.name,
        project: Projects.of(task),
        at: need.back_at || need.inserted_at,
        task: task,
        waits: false,
        text: nil,
        url: url,
        state: need.state,
        head: need.head,
        later: later_of(need, sessions)
      }
    end
  end

  # Whether a question names a pull request whose commit is not known yet.
  defp names_new?(question, %Need{head: head, title: url}),
    do: head == nil and names?(question.text, url)

  # Whether a message has the address of a pull request, and not that of
  # one whose number only starts the same.
  defp names?(text, url),
    do: is_binary(text) and Regex.match?(~r/#{Regex.escape(url)}(?!\d)/, text)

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
