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

  ## Later, and questions that lapse

  A question with a date in `until` is in Later: it is listed under the
  rows and not counted. `notify_user` puts it there with `later` (a date,
  a task to wait for, a condition in words, or several) or with `default`,
  which makes the question optional. `check/2`, which `Joseph.Needs.Watch`
  runs each minute, brings a row back when its date has come and notifies
  the user, and a task that ends makes the rows that wait for it due. A
  condition with no date is looked at again after 14 days. An optional
  question lapses instead, seven days after it was asked: it is settled as
  `lapsed` and Joseph is told to go on with the default.

  ## Pull requests

  A row of kind `pull_request` is the pull request of a task, on
  github.com or the host `GH_HOST` names: a `pr_recorded` event adds it,
  with the task as its `session_id`, 0 as its `seq` and the address as its
  `title`. `pull_requests/3` asks GitHub about each
  (`Joseph.Workspaces.pull_request_review/1`) and keeps the answer in
  `state`: the watch asks about a new one within a minute and about all of
  them every five. A merged or closed one is settled (`merged`, `closed`),
  which makes the rows that wait for it (`until_pr`) due. No answer
  changes nothing.

  `list/1` shows one once GitHub has answered and its task has ended, and
  not when another row covers it: the task's own row, an open question
  about the task or with the address in its text, or a question about the
  task that the user answered in the last ten minutes, while Joseph acts
  on the answer. A draft, and one whose checks still run, is in Later with
  no date, and so not counted.

  The user's Now button (`now/2`), what Joseph changes with `needs_you`
  (`change/5`) and what `check/2` does are written to the table as they
  happen and are in no log. `subscribe/0` gives a page
  `{:needs_changed, messages}` after each, with the messages whose
  questions closed.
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
  # The questions of Joseph's own the list holds for now, at most.
  @limit 12
  @lapse_days 7
  # When a condition with no date is looked at again, and the age from
  # which Joseph is reminded of a row, once in `@remind_days`.
  @look_again_days 14
  @remind_days 7
  # How long an answer may take to reach the task that waits for it.
  @passing_on 600
  @ended ~w(completed failed cancelled archived)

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
      waits = waits?(task)
      if waits, do: settle(where(open(), [n], n.task_id == ^task.id and n.waits), "replaced", at)
      later = if is_map(payload["later"]), do: payload["later"], else: %{}

      Repo.insert!(
        %Need{
          session_id: id,
          seq: seq,
          title:
            if(is_binary(payload["title"]), do: payload["title"]) ||
              default_title(payload["message"]),
          task_id: task && task.id,
          waits: waits,
          until: instant(later["until"]),
          until_task: later["task"],
          until_pr: later["pr"],
          until_words: later["when"],
          default: later["default"],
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

    # The rows that wait for this task to end are due: `check/2` brings
    # them back.
    if payload["to"] in @ended,
      do: Repo.update_all(where(open(), [n], n.until_task == ^id), set: [until: at])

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

  # The task's pull request, which is the newest address it reported. One
  # on another host has no row.
  def project(
        %Event{type: "pr_recorded", session_id: id, payload: %{"pr_url" => url}} = event,
        %Session{kind: kind}
      )
      when kind != "coordinator" do
    at = event.inserted_at || DateTime.utc_now()
    fresh = [settled_at: nil, settled_how: nil, answer: nil, state: nil, until: nil]
    fresh = fresh ++ [until_task: nil, until_pr: nil, until_words: nil, back_at: nil]

    if Joseph.Workspaces.github_pull_request?(url) do
      Repo.insert!(
        %Need{kind: "pull_request", session_id: id, seq: 0, title: url, inserted_at: at},
        on_conflict: [set: [title: url, inserted_at: at] ++ fresh],
        conflict_target: [:session_id, :seq]
      )
    else
      settle(open(id, 0), "replaced", at)
    end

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

  # A question about `task` waits for the task's answer if the task has a
  # question of its own open.
  defp waits?(task), do: task != nil and Sessions.open_question(task) != nil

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
  defp questions, do: where(open(), [n], n.kind == "question")
  defp pulls, do: where(open(), [n], n.kind == "pull_request")

  defp open(session_id, seq),
    do: where(open(), [n], n.session_id == ^session_id and n.seq == ^seq)

  defp settle(query, how, at, answer \\ nil, chosen \\ nil) do
    Repo.update_all(query,
      set: [settled_at: at, settled_how: how, answer: answer, chosen: chosen]
    )
  end

  ## Later

  @doc "The topic a page follows to hear of a change that no session event tells it of."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, "needs")

  # `closed` has the messages, as `{session_id, seq}`, whose questions closed.
  defp changed(closed \\ []),
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, "needs", {:needs_changed, closed})

  @doc """
  Checks what Joseph (`caller`) gave to put a question in Later: `later`,
  a map with any of `at` (a date and time on the user's clock), `task`
  (the ID of a task to wait for), `pr` (the ID of a task whose pull request
  is in the list, to wait for it to be merged or closed) and `when` (a
  condition in words), or
  `default`, what Joseph does when nobody answers. Returns `{:ok, stored}`,
  the map kept in the message's event, with `nil` for a question that
  stays in the list, or `{:error, message}`.
  """
  def later(later, default, caller, now \\ DateTime.utc_now())
  def later(nil, nil, _caller, _now), do: {:ok, nil}

  def later(nil, default, _caller, now) when is_binary(default),
    do:
      {:ok, %{"until" => iso(DateTime.add(now, @lapse_days, :day)), "default" => words(default)}}

  def later(%{} = later, nil, caller, now) do
    task = later["task"]
    pr = later["pr"]

    with {:ok, at} <- at(later["at"], caller, now),
         true <-
           (task == nil or waiting_for?(task)) ||
             {:error, "later.task is not a task that is still going."},
         true <-
           (pr == nil or (is_binary(pr) and Repo.exists?(where(pulls(), session_id: ^pr)))) ||
             {:error, "later.pr is not a task with a pull request in the list."},
         true <- at != nil or task != nil or pr != nil or words(later["when"]) != nil do
      at = at || DateTime.add(now, @look_again_days, :day)
      stored = %{"until" => iso(at), "task" => task, "pr" => pr, "when" => words(later["when"])}
      {:ok, Map.reject(stored, fn {_key, value} -> value == nil end)}
    else
      false -> later(:invalid, nil, caller, now)
      error -> error
    end
  end

  def later(_later, _default, _caller, _now) do
    {:error,
     "later must be an object with at, task, pr or when, which say what brings the row " <>
       "back. It cannot be given with default: an optional question waits in Later until " <>
       "it lapses."}
  end

  # A condition or a default as it is shown, after "when" or "then".
  defp words(text) when is_binary(text) do
    case text |> String.split() |> Enum.join(" ") |> String.replace(~r/\A(when|then) /i, "") do
      "" -> nil
      words -> Replies.snippet(words, @title_length)
    end
  end

  defp words(_other), do: nil

  defp at(nil, _caller, _now), do: {:ok, nil}

  defp at(text, caller, now) do
    with true <- is_binary(text),
         {:ok, naive} <- NaiveDateTime.from_iso8601(text <> ":00"),
         {zone, _source} = Joseph.Schedules.Zone.of_user(caller),
         [at | _] <- Joseph.Schedules.Zone.instants(naive, zone),
         :gt <- DateTime.compare(at, now) do
      {:ok, at}
    else
      _ ->
        {:error, "later.at must be a time to come on the user's clock, such as 2027-01-04T09:00."}
    end
  end

  defp waiting_for?(id) do
    match?(
      %Session{kind: kind, status: status} when kind != "coordinator" and status not in @ended,
      is_binary(id) && match?({:ok, _}, Ecto.UUID.cast(id)) && Repo.get(Session, id)
    )
  end

  defp iso(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp instant(text) do
    with true <- is_binary(text), {:ok, at, _offset} <- DateTime.from_iso8601(text) do
      %{at | microsecond: {0, 6}}
    else
      _ -> nil
    end
  end

  @doc """
  Whether Joseph may send one more question that stays in the list, about
  the tasks it named (`named`) and in place of message `replaces` of
  `session_id`. The list holds #{@limit} of Joseph's own at most: those in
  Later and those a task waits for are not counted. Returns `:ok`, or
  `{:error, message}` with the #{@limit}.
  """
  def room(session_id, named, replaces) do
    own =
      from(n in questions(), where: is_nil(n.until) and not n.waits, order_by: n.inserted_at)
      |> Repo.all()
      |> Enum.reject(&(&1.session_id == session_id and &1.seq == replaces))

    if length(own) < @limit or waits?(named_task(%{"tasks" => named})) do
      :ok
    else
      {:error,
       "The user's Needs you list holds #{@limit} questions of yours, which is the most, so " <>
         "nothing was sent. Settle one that is over (needs_you with id and settle), put " <>
         "two together in one message (replaces), or send this one with later. The " <>
         "#{@limit}:\n" <> lines(own)}
    end
  end

  # The rows as Joseph reads them, one to a line, oldest first.
  defp lines(needs), do: Enum.map_join(needs, "\n", &line/1)

  defp line(%Need{} = need) do
    notes =
      [
        "#{if(need.kind == "question", do: "asked", else: "since")} " <>
          Calendar.strftime(need.inserted_at, "%-d %b %Y"),
        need.task_id && "about task #{need.task_id}",
        need.settled_how in ["answered", "replied"] && "the user said: #{need.answer}",
        need.settled_how == "lapsed" && "lapsed #{iso(need.settled_at)}",
        need.until && is_nil(need.default) && "in Later until #{iso(need.until)}",
        need.until_task && "or until task #{need.until_task} ends",
        need.until_pr && "or until the pull request of task #{need.until_pr} is merged or closed",
        need.until_words && "or when #{need.until_words}",
        need.until && need.default && "lapses #{iso(need.until)}",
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

  @doc """
  The list as `needs_you` gives it to Joseph, at `now`: its questions that
  are open, those in Later and those that lapsed in the last
  #{@look_again_days} days, from every conversation, and the pull requests
  of tasks, oldest first.
  """
  def report(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@look_again_days, :day)

    Repo.all(
      from n in Need,
        where: is_nil(n.settled_at) or (n.settled_how == "lapsed" and n.settled_at > ^since),
        order_by: n.inserted_at
    )
    |> case do
      [] -> "The user's Needs you list holds no question of yours and no pull request."
      needs -> lines(needs)
    end
  end

  @doc """
  What Joseph (`caller`) changes about the question or pull request `id`
  with `needs_you`:
  `settle`, a few words on how it ended, closes it, and `later`, as
  `later/4` takes it or `"now"`, moves it to Later or back. Returns
  `{:ok, report}`, the list as it then stands, or `{:error, message}`.
  """
  def change(caller, id, settle, later, now \\ DateTime.utc_now()) do
    with %Need{} = need <- find(id),
         {:ok, later} <- if(is_map(later), do: later(later, nil, caller, now), else: {:ok, later}),
         :ok <- alter(need, settle, later, now) do
      {:ok, report(now)}
    else
      {:error, message} ->
        {:error, message <> " Nothing was changed."}

      _ ->
        {:error,
         "Give the id of an open question or pull request, as needs_you lists them, with either " <>
           "settle or later. An optional question cannot be moved: it lapses by itself. " <>
           "Nothing was changed."}
    end
  end

  defp alter(need, words, nil, now) when is_binary(words) do
    settle(where(Need, id: ^need.id), "settled", now, Replies.snippet(words))
    changed([{need.session_id, need.seq}])
  end

  defp alter(%Need{default: nil} = need, nil, "now", now), do: back(need, now)

  defp alter(%Need{default: nil} = need, nil, %{} = later, _now) do
    move(need,
      until: instant(later["until"]),
      until_task: later["task"],
      until_pr: later["pr"],
      until_words: later["when"]
    )
  end

  defp alter(_need, _settle, _later, _now), do: nil

  defp find(<<kind, "-", id::binary>>) when kind in ~c"qp" do
    with {:ok, id} <- Ecto.UUID.cast(id), %Need{settled_at: nil} = need <- Repo.get(Need, id) do
      need
    else
      _ -> nil
    end
  end

  defp find(_other), do: nil

  defp move(%Need{id: id}, fields) do
    Repo.update_all(where(Need, id: ^id), set: fields)
    changed()
  end

  defp back(need, at),
    do: move(need, until: nil, until_task: nil, until_pr: nil, until_words: nil, back_at: at)

  @doc """
  Brings the row `id` back from Later because the user says its condition
  has come about (the row's Now button). An optional question stays.
  """
  def now(id, at \\ DateTime.utc_now()) do
    case find(id) do
      %Need{default: nil, until: %DateTime{}} = need -> back(need, at)
      _ -> nil
    end
  end

  @doc """
  The timed look at the list, at `now`. A row in Later whose date has
  come is back in the list, and the user is notified with `notify`
  (`Joseph.Push.notify/2`). An optional question whose date has come has
  lapsed. An answer the user gave more than ten minutes ago, to a
  question a task waited for, no longer stands in for that task while it
  still waits: Joseph did not pass it on, so the task has a row again.
  Joseph is told of what lapsed, and once in #{@remind_days} days of the
  rows older than #{@look_again_days} days.
  """
  def check(now \\ DateTime.utc_now(), notify \\ &Joseph.Push.notify/2) do
    {lapsed, back} = Enum.split_with(Repo.all(where(open(), [n], n.until <= ^now)), & &1.default)

    # A pull request that still cannot be acted on comes back unannounced.
    for need <- back, back(need, now), need.state not in ["draft", "pending"] do
      body = Joseph.Secrets.masked(need.title)

      notify.(
        %{
          title: "Back in Needs you",
          body: body,
          url: "/",
          tag: "need-#{need.id}",
          category: "message"
        },
        seen_in: ["dashboard"]
      )
    end

    settle(where(Need, [n], n.id in ^Enum.map(lapsed, & &1.id)), "lapsed", now)

    tell(lapsed, "needs-lapsed:", now, """
    Nobody answered these optional questions in #{@lapse_days} days, so they have lapsed \
    and are off the user's Needs you list. Go on with the default of each:
    """)

    {unpassed, _} =
      Repo.update_all(
        from(n in Need,
          where:
            n.waits and n.settled_how in ["answered", "replied"] and
              n.settled_at < ^DateTime.add(now, -@passing_on, :second)
        ),
        set: [waits: false]
      )

    reminded? =
      Repo.exists?(
        from i in Sessions.Input,
          where:
            like(i.idempotency_key, "needs-old:%") and
              i.inserted_at > ^DateTime.add(now, -@remind_days, :day)
      )

    old = DateTime.add(now, -@look_again_days, :day)

    unless reminded? do
      questions()
      |> where([n], is_nil(n.until) and coalesce(n.back_at, n.inserted_at) < ^old)
      |> Repo.all()
      |> tell("needs-old:", now, """
      These questions have been in the user's Needs you list for more than \
      #{@look_again_days} days. Deal with each one now with needs_you: settle it if it \
      is over, move it to Later with what will bring it back, or settle it and ask again \
      in other words:
      """)
    end

    if lapsed != [] or unpassed > 0, do: changed(Enum.map(lapsed, &{&1.session_id, &1.seq}))
    :ok
  end

  # A message from the server to the conversation of Joseph's in use.
  defp tell([], _key, _now, _text), do: :ok

  defp tell(needs, key, now, text) do
    with %Session{id: id} <- Sessions.coordinator() do
      Sessions.send_input(id, %{
        body: text <> lines(needs),
        sender: "server",
        idempotency_key: "#{key}#{id}:#{DateTime.to_unix(now)}"
      })
    end
  end

  @doc """
  Tells `coordinator`, a conversation of Joseph's that has just started,
  of the open questions that earlier conversations left in the list.
  """
  def hand_over(%Session{kind: "coordinator", id: id}) do
    from(n in questions(), where: n.session_id != ^id, order_by: n.inserted_at)
    |> Repo.all()
    |> tell("needs-open:", DateTime.utc_now(), """
    Earlier conversations left these questions of yours in the user's Needs you list. \
    They are still yours to settle or move, with needs_you:
    """)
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
  Whether a question about the task `task_id` is still open. Such a task
  is not archived by the server, which would take the question off the
  list unanswered (`Joseph.Sessions.AutoArchive`).
  """
  def open_about?(task_id) when is_binary(task_id),
    do: Repo.exists?(where(open(), [n], n.task_id == ^task_id))

  @doc """
  How many rows of `list/1` are not in Later: the number beside the
  group's heading and, with the open permission requests, the yellow
  number.
  """
  def count, do: Enum.count(list(), &(&1.later == nil))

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
  The rows at `now`, newest first. Each is a map with:

    * `:id`, which is the row's for good (`q-` and the question's ID,
      `t-` and the task's, or `p-` and the pull request row's);
    * `:kind`, `:question`, `:task` or `:pull_request`;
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

  # The pull requests that no row of `rows` covers: see the moduledoc.
  defp uncovered(rows, now) do
    needs = Repo.all(where(pulls(), [n], not is_nil(n.state)))
    ids = Enum.flat_map(needs, &[&1.session_id, &1.until_task, &1.until_pr])
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})

    answered =
      Repo.all(
        from n in Need,
          where:
            n.task_id in ^ids and n.settled_how in ["answered", "replied"] and
              n.settled_at > ^DateTime.add(now, -@passing_on, :second),
          select: n.task_id
      )

    for need <- needs,
        task = sessions[need.session_id],
        task.status in @ended and task.id not in answered,
        not Enum.any?(rows, &((&1.task && &1.task.id == task.id) || names?(&1.text, need.title))) do
      %{
        id: "p-" <> need.id,
        kind: :pull_request,
        title: task.name,
        project: Projects.of(task),
        at: need.back_at || need.inserted_at,
        task: task,
        waits: false,
        text: nil,
        url: need.title,
        state: need.state,
        later: later(need, sessions)
      }
    end
  end

  # Whether a message has the address of a pull request, and not that of
  # one whose number only starts the same.
  defp names?(text, url),
    do: is_binary(text) and Regex.match?(~r/#{Regex.escape(url)}(?!\d)/, text)

  defp later(%Need{until: nil, state: state}, _sessions) when state in ["draft", "pending"] do
    waits = if state == "draft", do: "it is no longer a draft", else: "its checks have run"
    %{until: nil, words: nil, task: nil, pr: nil, default: nil, github: waits}
  end

  defp later(%Need{until: nil}, _sessions), do: nil

  defp later(need, sessions) do
    %{
      until: need.until,
      words: need.until_words,
      task: sessions[need.until_task] && sessions[need.until_task].name,
      pr: sessions[need.until_pr] && sessions[need.until_pr].name,
      default: need.default,
      github: nil
    }
  end

  @doc """
  Asks GitHub, with `ask`, about the pull requests in the list, or with
  `new: true` only about those it has not answered about yet. An open
  one keeps what GitHub said; a merged or closed one is settled, and the
  rows that wait for it are due. No answer (`:unknown`) changes nothing.
  """
  def pull_requests(now \\ DateTime.utc_now(), opts \\ [], ask \\ nil) do
    ask = ask || (&Joseph.Workspaces.pull_request_review/1)
    query = if opts[:new], do: where(pulls(), [n], is_nil(n.state)), else: pulls()
    needs = Repo.all(query)

    needs
    |> Task.async_stream(&ask.(&1.title), max_concurrency: 4, timeout: :infinity)
    |> Enum.zip(needs)
    |> Enum.each(fn {{:ok, answer}, need} ->
      row = where(open(), [n], n.id == ^need.id and n.title == ^need.title)

      case answer do
        {:open, state} ->
          Repo.update_all(row, set: [state: state])

        gone when gone in [:merged, :closed] ->
          settle(row, to_string(gone), now)
          Repo.update_all(where(open(), [n], n.until_pr == ^need.session_id), set: [until: now])

        _unknown ->
          :ok
      end
    end)

    if needs != [], do: changed()
    :ok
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
        text: event.payload["message"],
        session_id: need.session_id,
        seq: need.seq,
        options: Joseph.Reactions.offered(event),
        conversation: if(asked_in && Session.closed?(asked_in), do: asked_in.conversation),
        settled: need.settled_at && Map.take(need, [:settled_at, :settled_how, :answer, :chosen]),
        later: later(need, sessions)
      }
    end
  end
end
