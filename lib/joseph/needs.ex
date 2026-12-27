defmodule Joseph.Needs do
  @moduledoc """
  What waits for the user, as the rows of the "Needs you" group at the
  top of the task list.

  A row is one of three things:

    * a question, which is a message of Joseph's with buttons
      (`notify_user` with `reactions`);
    * a task that waits for an answer to a question of its own, or is
      marked as needing a look, read from the sessions as they stand
      (`Joseph.Tasks.list_tasks/1`);
    * the pull request of a task that has ended.

  Questions and pull requests are kept in the `needs` table. A row there
  is open until it is settled, and `settled_how` says how that came
  about. One thing is one row: a question can stand for a task, and
  either can stand for a pull request.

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
      still queued, opens the question again;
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
  over, whatever its task does short of being archived: the archive takes
  the questions about the task off the list (`task`).

  ## One answer

  A question is answered once. `admit/3` says whether an input of the
  user's may still answer the question it names, and the session server
  asks it in the transaction that queues the input, so that two answers
  sent at once cannot both be taken. A button is taken only while its
  question is open. A reply to a question of an earlier conversation is
  too, because it carries the question to an agent that never saw it. A
  reply in the conversation in use is always a message: it settles the
  question if that is open, and is otherwise read as any other reply.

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
  `state`: the watch asks about a new one within a minute and about all of
  them every five. A merged or closed one is settled (`merged`, `closed`).
  No answer changes nothing.

  `list/1` shows one once GitHub has answered and a task that reported it
  has ended, and not when another row covers it (`covers?/3`): the row of
  one of its tasks, a question in the list that is about one of its tasks
  or has the address in its text, or such a question that the user
  answered in the last ten minutes, while Joseph acts on the answer. A
  question the user put off to Later covers it only with the address in
  its text, so a question about something else leaves the pull request
  its row. A question that was sent straight to Later covers none, as it
  stands for no task. A draft, and one whose checks still run, is under
  Later with no date, and so not counted.
  """

  import Ecto.Query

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
  # How long an answer may take to reach the task that waits for it.
  @passing_on 600
  @ended ~w(completed failed cancelled archived)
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
      settle(open(id, old), if(asks?, do: "replaced", else: "withdrawn"), at)
    end

    if asks? do
      later = sent_later(payload)
      task = named_task(payload)
      # A question that is sent straight to Later waits for no task.
      waits = later == %{} and waits?(task)
      if waits, do: settle(where(open(), [n], n.task_id == ^task.id and n.waits), "replaced", at)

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
    if payload["from"] == "waiting_input", do: carried_on(id, at)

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
    fresh = [settled_at: nil, settled_how: nil, answer: nil, state: nil, back_at: nil] ++ @in_list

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
  # waited for its answer, and one the user answered no longer stands in
  # for the task (`covered/0`).
  defp carried_on(id, at) do
    settle(where(open(), [n], n.task_id == ^id and n.waits), "task", at)
    Repo.update_all(from(n in Need, where: n.task_id == ^id and n.waits), set: [waits: false])
  end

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

  # What a question was sent straight to Later with: `later` and `default`
  # as Joseph gave them, or an empty map for one that went into the list.
  defp sent_later(%{"later" => %{} = later}), do: later
  defp sent_later(_payload), do: %{}

  # A question about `task` waits for the task's answer if the task has a
  # question of its own open.
  defp waits?(task), do: task != nil and Sessions.open_question(task) != nil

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

    * an optional question that is due has lapsed, and Joseph is told to
      go on with its default;
    * any other row in Later that is due is back in the list, and the
      user is notified with `notify` (`Joseph.Push.notify/2`) of each
      that `list/1` then has outside Later, by the title it has there.
      GitHub is asked first about a pull request that is due, so that
      one merged meanwhile goes and is not announced;
    * an answer the user gave more than ten minutes ago, to a question a
      task waited for, no longer stands in for that task while it still
      waits: Joseph did not pass it on, so the task has a row again;
    * once in #{@remind_days} days Joseph is told of the questions that
      have been in the list for more than #{@look_again_days} days.
  """
  def check(now \\ DateTime.utc_now(), notify \\ &Joseph.Push.notify/2) do
    lapsed = lapse(now)
    pull_requests(now, due: true)
    back = bring_back(where(due(now), [n], is_nil(n.default)), now)

    {unpassed, _} =
      Repo.update_all(
        from(n in Need,
          where:
            n.waits and n.settled_how in ["answered", "replied"] and
              n.settled_at < ^DateTime.add(now, -@passing_on, :second)
        ),
        set: [waits: false]
      )

    remind(now)

    if lapsed != [] or back != [] or unpassed > 0,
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
  Asks GitHub, with `ask`, about the pull requests in the list: with
  `new: true` only about those it has not answered about yet, and with
  `due: true` only about those in Later that are due. Each address is
  asked about once, and the answer is for the row of every task that
  reported it. An open one keeps what GitHub said, and a merged or closed
  one is settled. No answer (`:unknown`) changes nothing.
  """
  def pull_requests(now \\ DateTime.utc_now(), opts \\ [], ask \\ nil) do
    ask = ask || (&Joseph.Workspaces.pull_request_review/1)

    query =
      cond do
        opts[:new] -> where(pulls(), [n], is_nil(n.state))
        opts[:due] -> where(due(now), [n], n.kind == "pull_request")
        true -> pulls()
      end

    urls = Repo.all(from n in query, distinct: true, select: n.title)

    urls
    |> Task.async_stream(ask, max_concurrency: 4, timeout: :infinity)
    |> Enum.zip(urls)
    |> Enum.each(fn {{:ok, answer}, url} ->
      # A task that reported another address meanwhile has no row here.
      rows = where(pulls(), [n], n.title == ^url)

      case answer do
        {:open, state} -> Repo.update_all(rows, set: [state: state])
        gone when gone in [:merged, :closed] -> settle(rows, to_string(gone), now)
        _unknown -> :ok
      end
    end)

    if urls != [], do: changed()
    :ok
  end

  ## Reading the list

  @doc """
  How the question that is message `seq` of `session_id` was settled with
  none of its buttons: a map with `:settled_how` (`replied`, `withdrawn`,
  `replaced`, `task`, `lapsed` or `settled`), `:settled_at` and
  `:default`, or `nil` for a question that is open or was answered with a
  button, and for a message that is none. The conversation draws such a
  message's buttons grey.
  """
  def closed(session_id, seq) when is_binary(session_id) and is_integer(seq) do
    Repo.one(
      from n in Need,
        where:
          n.session_id == ^session_id and n.seq == ^seq and
            n.settled_how in ["replied", "withdrawn", "replaced", "task", "lapsed", "settled"],
        select: map(n, [:settled_how, :settled_at, :default])
    )
  end

  def closed(_session_id, _seq), do: nil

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
      `t-` and the task's, or `p-` and the pull request row's);
    * `:kind`, `:question`, `:task` or `:pull_request`;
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
      while it is open;
    * for a pull request, `:url` and `:state`, GitHub's last word, with
      the task's name as the title;
    * `:later`, `nil` for a row that is not in Later and otherwise a
      map with `:until`, `:words`, `:task` and `:pr` (the name of the
      task it waits for, or whose pull request it waits for), `:default`
      and `:github`, what GitHub has to say before a pull request can be
      acted on (it then has no date).
  """
  def list(now \\ DateTime.utc_now()) do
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
          text: asked && asked.payload["question"],
          later: nil
        }
      end

    rows = rows(Repo.all(questions())) ++ tasks
    Enum.sort_by(rows ++ uncovered(rows, now), & &1.at, {:desc, DateTime})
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
  # is open, in the list or put off to Later, or one the user answered
  # whose answer is on its way to the task. `waits` is taken off when the
  # task's question is over.
  defp covered do
    Repo.all(
      from n in Need,
        where:
          not is_nil(n.task_id) and n.waits and
            (is_nil(n.settled_at) or n.settled_how in ["answered", "replied"]),
        select: n.task_id
    )
  end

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

  # The pull requests that no row of `rows` covers, each once: see the
  # moduledoc. The row is that of the task that reported it last, among
  # those that have ended.
  defp uncovered(rows, now) do
    needs =
      Repo.all(from n in pulls(), where: not is_nil(n.state), order_by: [desc: n.inserted_at])

    ids = Enum.flat_map(needs, &[&1.session_id, &1.until_task, &1.until_pr])
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
    ended? = &match?(%Session{status: status} when status in @ended, sessions[&1.session_id])

    # The questions the user has just answered, while Joseph acts on the
    # answer.
    answered =
      rows(
        Repo.all(
          from n in Need,
            where:
              n.kind == "question" and n.settled_how in ["answered", "replied"] and
                n.settled_at > ^DateTime.add(now, -@passing_on, :second)
        )
      )

    for {url, same} <- Enum.group_by(needs, & &1.title),
        need = Enum.find(same, ended?),
        tasks = Enum.map(same, & &1.session_id),
        not Enum.any?(rows ++ answered, &covers?(&1, tasks, url)) do
      task = sessions[need.session_id]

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
        state: need.state,
        later: later_of(need, sessions)
      }
    end
  end

  # Whether `row` is the one row for the pull request at `url`, which
  # `tasks` reported. A row in the list, and a question answered a moment
  # ago, covers it when it is about one of the tasks or has the address
  # in its text. A question the user put off covers it only with the
  # address, since it may be about something else, and one that was sent
  # straight to Later covers nothing, here as in `project/2`.
  defp covers?(row, tasks, url) do
    cond do
      row.later == nil or row[:settled] != nil -> about?(row, tasks) or names?(row.text, url)
      row[:sent_later] -> false
      true -> names?(row.text, url)
    end
  end

  defp about?(row, tasks), do: row.task != nil and row.task.id in tasks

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
