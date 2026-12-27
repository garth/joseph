defmodule Joseph.Topics do
  @moduledoc """
  Topics: the threads of one conversation with Joseph, which the web app
  filters the conversation by (`docs/topic-filter-plan.md`).

  A topic is a name inside one conversation (one of Joseph's sessions).
  A reset starts a new session, so it starts with no topics, and nothing
  carries over. Names are matched without regard to case (`key/1`), so a
  topic keeps the spelling it was first written with. There is no
  lifecycle but `rename/3`: topics are never archived. The caps are
  `max_name/0` characters for a name, `max_per_message/0` topics on a
  message and `max_per_conversation/0` in a conversation, and a name in
  which `Joseph.Secrets.secret?/2` finds a secret is refused.

  ## Filing

  Every message of Joseph's has at least one topic: the ones it names in
  `notify_user`, or else the topics of the tasks it names, or of the user
  messages it answers, or else `default/0` (`for_notify/3`), each worked
  out one with the source it came from (`topics_source`). A message
  from the user gets its topics later, from Joseph: from its answer (each
  `user_notified` records the user messages it `answers`, and files them
  under its own topics), from a reaction of Joseph's or from
  `Joseph.Topics.Backfill`, and, when nothing has filed it within
  `grace/0`, from `settle/1`, which files it under `default/0`. A reply to
  one of Joseph's messages (`Joseph.Replies`) goes at once under the topics
  that message has, as `reply`, the weakest source after `default`, so
  any filing of Joseph's replaces them. The topic
  view a message was sent in never files it: Joseph's agent is told the
  topic only as a hint (`prepare/1`).

  Each filing has a `source`, and a stronger source replaces the weaker
  tags of a message while a weaker one never replaces a stronger
  (`rank/1`). Tags of the same strength add up, to the cap.

  ## The projection

  The rows in `message_topics` and `topics` are a projection of the log
  of Joseph's session. Each event that files a message carries what it
  files, and the session server writes the rows in the same transaction
  as the event (`project/1`). So a conversation that has ended, which
  takes no events, takes no topics either, and `rebuild/1` writes a
  conversation's rows again from its log. The events are `user_notified`
  (`topics`, `answers` and `topics_source`), `reacted_to_user` (`topics` and
  `topics_source`), `topics_set` (`files`, each with `seq`, `topics`
  and `source`) and `input_queued` with `reply_to`.

  A task's topics are kept by name in `task_topics`, since a task can
  outlive the conversation that started it.

  ## Colours

  The web app draws each message and each task in the colour of its
  topic. A topic gets one of `palette/0` colours, numbered from 1, when
  the projection makes it (`new_colour/2`): the colour fewest of the
  conversation's topics have, the lowest number on a tie. So the first
  `palette/0` topics of a conversation all differ, the colours go round
  again after that, and one a merge freed is used again first. The number
  is kept in the topic's row. It comes from the order of the log alone,
  so `rebuild/1` gives every topic the colour it had, with no event of
  its own. `default/0` has none and is drawn in the neutral colour. A
  rename keeps the colour, a merge keeps the colour of the topic merged
  into, and a topic renamed from `default/0` gets one then. `colour/1`
  is the colour of a message or a task: that of its first topic that has
  one.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Topics.{MessageTopic, TaskTopic, Topic}

  @max_name 40
  @max_per_message 3
  @max_per_conversation 50
  @default "General"
  @grace :timer.minutes(2)
  # How far back `settle/1` looks for user messages nothing has filed.
  @settle_window :timer.hours(1)

  # Nothing files as `classifier` or `view` any more, but older events of
  # Joseph's carry them as `topics_source`, so they keep their rank. A
  # reply takes the topics of the message it answers as `reply`, which any
  # filing of Joseph's or the user's replaces.
  @sources ~w(default reply classifier view joseph user)

  # How many colours topics are drawn in: `--topic-1` to `--topic-12` in
  # `assets/css/app.css`.
  @palette 12

  @doc "The most characters a topic's name may have."
  def max_name, do: @max_name

  @doc "The most topics one message may be filed under."
  def max_per_message, do: @max_per_message

  @doc "The most topics one conversation may have."
  def max_per_conversation, do: @max_per_conversation

  @doc "The topic of a message nothing else files."
  def default, do: @default

  @doc "How many colours topics are drawn in. They are numbered from 1."
  def palette, do: @palette

  @doc """
  The colour a message or a task is drawn in, from its topics in order
  (maps with `colour`): the colour of the first that has one, or `nil`
  when none has, as with no topics or `default/0` alone.
  """
  def colour(topics) when is_list(topics), do: Enum.find_value(topics, &Map.get(&1, :colour))
  def colour(_topics), do: nil

  @doc "How long a user message may wait for a topic before `settle/1` files it."
  def grace, do: Application.get_env(:joseph, :topic_grace, @grace)

  @doc "The sources a filing can have, weakest first."
  def sources, do: @sources

  @doc "How strong a source is: a stronger one replaces the weaker tags of a message."
  def rank(source), do: Enum.find_index(@sources, &(&1 == source)) || -1

  @doc "What makes two names one topic: the name folded for case."
  def key(name), do: name |> :string.casefold() |> to_string()

  @doc """
  Puts a name in its stored form: trimmed, with each run of white space
  made one space. Returns `{:ok, name}` or `{:error, reason}`, where the
  reason is written for Joseph.
  """
  def normalise(name) when is_binary(name) do
    name = name |> String.split() |> Enum.join(" ")

    cond do
      name == "" ->
        {:error, "a topic needs a name"}

      String.length(name) > @max_name ->
        {:error, "the topic #{inspect(name)} is longer than #{@max_name} characters"}

      String.match?(name, ~r/[\p{C}]/u) ->
        {:error, "the topic #{inspect(name)} holds a control or invisible character"}

      Joseph.Secrets.secret?(name) ->
        {:error, "a topic's name must not hold anything like a password, token or key"}

      true ->
        {:ok, name}
    end
  end

  def normalise(_name), do: {:error, "each topic must be a string"}

  @doc """
  Checks a list of names and gives each the spelling it already has in the
  conversation `session_id`, when it has one. Returns `{:ok, names}`, with
  repeats taken out, or `{:error, reason}` for a name that is not allowed,
  more than `max_per_message/0` names, or new names that would take the
  conversation past `max_per_conversation/0`.
  """
  def resolve(session_id, names) when is_list(names) do
    with {:ok, names} <- normalise_all(names),
         :ok <- check_count(names) do
      existing = names_by_key(session_id)
      resolved = Enum.map(names, &Map.get(existing, key(&1), &1))
      new = Enum.count(names, &(not Map.has_key?(existing, key(&1))))

      if new > 0 and map_size(existing) + new > @max_per_conversation do
        {:error,
         "this conversation already has #{map_size(existing)} topics, and a conversation has " <>
           "#{@max_per_conversation} at most. Use one of these: " <>
           shown(Enum.sort(Map.values(existing)))}
      else
        {:ok, resolved}
      end
    end
  end

  def resolve(_session_id, _names), do: {:error, "topics must be a list of names"}

  @doc """
  Checks names on their own, outside any conversation: `{:ok, names}`
  with repeats taken out, or `{:error, reason}`.
  """
  def check(names) when is_list(names) do
    with {:ok, names} <- normalise_all(names), :ok <- check_count(names), do: {:ok, names}
  end

  def check(_names), do: {:error, "topics must be a list of names"}

  defp normalise_all(names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case normalise(name) do
        {:ok, name} -> {:cont, {:ok, acc ++ [name]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, Enum.uniq_by(names, &key/1)}
      error -> error
    end
  end

  defp check_count(names) do
    if length(names) > @max_per_message,
      do: {:error, "a message has #{@max_per_message} topics at most"},
      else: :ok
  end

  defp names_by_key(session_id) do
    Repo.all(from t in Topic, where: t.session_id == ^session_id, select: {t.key, t.name})
    |> Map.new()
  end

  ## What Joseph's messages and reactions are filed under

  @doc """
  The topics and the answered user messages of a message Joseph sends:
  `{:ok, names, answers, source}` or `{:error, reason}`. `names` is what
  Joseph gave, filed as `joseph`. When it gave none (`nil` or an empty
  list) they are worked out: the topics of the tasks `task_ids` names,
  as `joseph`, else those of the user messages it answers, as the
  strongest source those messages were filed by, else `default/0` as
  `default`. So a guess is never filed as if Joseph had chosen it, and
  the automatic sorting (`Joseph.Topics.Backfill`) still picks it up.

  `answers` is `answered/1` for a message whose topics come from the
  messages it answers. A message with topics of its own, Joseph's or its
  tasks', answers only the user's messages that reached the agent after
  Joseph's previous message: one that comes later in a long turn, about
  another task, does not take the user's question, already answered, to
  its own topics.
  """
  def for_notify(%Session{id: id}, names, task_ids) do
    {fresh, turn} = turn_answers(id)

    case {names, task_names(task_ids || [])} do
      {[_ | _], _tasks} ->
        with {:ok, names} <- resolve(id, names), do: {:ok, names, fresh, "joseph"}

      {_none, [_ | _] = tasks} ->
        {names, source} = fallback(id, tasks, "joseph")
        {:ok, names, fresh, source}

      {_none, []} ->
        answers = if fresh == [], do: turn, else: fresh
        tags = id |> of_messages(answers) |> Map.values() |> List.flatten()
        source = tags |> Enum.map(& &1.source) |> Enum.max_by(&rank/1, fn -> "default" end)
        {names, source} = fallback(id, Enum.map(tags, & &1.name), source)
        {:ok, names, answers, source}
    end
  end

  defp fallback(id, inferred, source) do
    inferred = inferred |> Enum.uniq_by(&key/1) |> Enum.take(@max_per_message)

    case inferred != [] and resolve(id, inferred) do
      {:ok, [_ | _] = names} -> {names, source}
      _none_or_error -> {[@default], "default"}
    end
  end

  @doc """
  What a reaction of Joseph's on the user's message `seq` files it under:
  `{:ok, %{topics: names, topics_source: source}}`, `{:ok, %{}}` when it
  files nothing, or `{:error, reason}`. With `names` the message goes
  under them as Joseph's. Without, a message that has no topic yet takes
  the topics of Joseph's latest message, or `default/0`, as a default.
  """
  def for_reaction(%Session{id: id}, seq, names) do
    case names do
      [_ | _] ->
        with {:ok, names} <- resolve(id, names),
             do: {:ok, %{topics: names, topics_source: "joseph"}}

      _none ->
        if Repo.exists?(from m in MessageTopic, where: m.session_id == ^id and m.seq == ^seq),
          do: {:ok, %{}},
          else: {:ok, %{topics: latest_of_joseph(id) || [@default], topics_source: "default"}}
    end
  end

  defp latest_of_joseph(id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^id and e.type == "user_notified",
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
    )
    |> case do
      %{"topics" => [_ | _] = names} -> names
      _ -> nil
    end
  end

  @doc """
  The user messages a message Joseph sends now answers, as the `seq` of
  each one's `input_queued` event. They are the user's messages of the
  current turn: the one that began it, when the user sent it, and those
  the user typed into it while it ran. Of those, the ones that reached
  the agent after Joseph's previous message are meant, or all of them
  when none did, since Joseph may answer one message in several. A
  reaction the user chose is an answer and no message, so it is left out.
  """
  def answered(session_id) do
    case turn_answers(session_id) do
      {[], turn} -> turn
      {fresh, _turn} -> fresh
    end
  end

  # The user messages of the current turn that reached the agent after
  # Joseph's previous message, and all of the turn's, as `input_queued`
  # seqs.
  defp turn_answers(session_id) do
    inputs =
      Repo.all(
        from e in Event,
          where: e.session_id == ^session_id and e.type in ["input_delivered", "input_sent"],
          order_by: [desc: e.seq],
          limit: 50,
          select: {e.seq, e.type, e.sender, e.payload}
      )

    # The turn began with the newest input the agent took up while idle.
    {in_turn, began} =
      Enum.split_while(inputs, fn {_seq, type, _sender, payload} ->
        not (type == "input_delivered" and payload["reason"] == nil)
      end)

    typed_in =
      for {seq, "input_sent", "user", payload} <- Enum.reverse(in_turn),
          payload["reason"] == nil,
          do: {seq, payload["input_seq"]}

    started =
      case began do
        [{seq, _type, "user", payload} | _] -> [{seq, payload["input_seq"]}]
        _ -> []
      end

    turn = started ++ typed_in
    last = last_notified(session_id)
    fresh = Enum.filter(turn, fn {seq, _input_seq} -> seq > last end)
    {queued_of(session_id, fresh), queued_of(session_id, turn)}
  end

  defp queued_of(session_id, inputs) do
    inputs
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&is_integer/1)
    |> then(&queued_events(session_id, &1))
  end

  defp last_notified(session_id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id and e.type == "user_notified",
        select: max(e.seq)
    ) || 0
  end

  defp queued_events(_session_id, []), do: []

  defp queued_events(session_id, input_seqs) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "input_queued" and e.sender == "user" and
            fragment("json_extract(?, '$.input_seq')", e.payload) in ^input_seqs,
        order_by: e.seq,
        select: {e.seq, e.payload}
    )
    |> Enum.reject(fn {_seq, payload} -> payload["reaction"] end)
    |> Enum.map(&elem(&1, 0))
  end

  ## Tasks

  @doc "The names of the topics of the tasks `task_ids`, in the order given."
  def task_names(task_ids) when is_list(task_ids) do
    rows =
      Repo.all(
        from t in TaskTopic,
          where: t.session_id in ^task_ids,
          order_by: [asc: t.inserted_at, asc: t.key],
          select: {t.session_id, t.name}
      )

    task_ids
    |> Enum.flat_map(fn id -> for {^id, name} <- rows, do: name end)
    |> Enum.uniq_by(&key/1)
  end

  @doc "The names of a task's topics."
  def of_task(task_id), do: task_names([task_id])

  @doc """
  The topics of the tasks `task_ids` as the conversation
  `conversation_id` has them, for drawing: a map from each task that has
  any to a list of `%{name, colour}`, in the order the task was given
  them. A name the conversation has no topic of has no colour, and
  neither has any name when `conversation_id` is `nil`.
  """
  def of_tasks([], _conversation_id), do: %{}

  def of_tasks(task_ids, nil) when is_list(task_ids) do
    Repo.all(
      from t in TaskTopic,
        where: t.session_id in ^task_ids,
        order_by: [asc: t.inserted_at, asc: t.key],
        select: {t.session_id, %{name: t.name, colour: nil}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  def of_tasks(task_ids, conversation_id) when is_list(task_ids) do
    Repo.all(
      from t in TaskTopic,
        left_join: c in Topic,
        on: c.session_id == ^conversation_id and c.key == t.key,
        where: t.session_id in ^task_ids,
        order_by: [asc: t.inserted_at, asc: t.key],
        select: {t.session_id, %{name: coalesce(c.name, t.name), colour: c.colour}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Gives the task `task_id` the topics `names`, beside any it has. Names
  that are not allowed are left out. They read back in the order given,
  so the first gives the task its colour.
  """
  def tag_task(task_id, names) when is_list(names) do
    now = DateTime.utc_now()

    rows =
      for name <- names, {:ok, name} <- [normalise(name)] do
        %{session_id: task_id, name: name, key: key(name)}
      end
      |> Enum.uniq_by(& &1.key)
      |> Enum.with_index()
      |> Enum.map(fn {row, index} ->
        Map.put(row, :inserted_at, DateTime.add(now, index, :microsecond))
      end)

    Repo.insert_all(TaskTopic, rows, on_conflict: :nothing)
    :ok
  end

  @doc """
  The topics a task started by Joseph now takes when `start_task` names
  none: those of the user messages the turn answers.
  """
  def inherited(%Session{id: id}) do
    id
    |> of_messages(answered(id))
    |> Map.values()
    |> List.flatten()
    |> Enum.map(& &1.name)
    |> Enum.uniq_by(&key/1)
    |> Enum.take(@max_per_message)
  end

  ## Renaming

  @doc """
  Renames the topic `from` of the conversation `session` to `to`, for
  Joseph's `rename_topic` tool. Every message filed under `from` is then
  filed under `to`. When `to` is the name of another topic of the
  conversation the two are merged: a message filed under both keeps one
  link, with the stronger source, and `from` is gone. A name that differs
  from the topic's only in case renames it in place. The change is a
  `topic_renamed` event, which `project/1` applies, so `rebuild/1` repeats
  it. Returns `{:ok, %{name, messages, merged}}`, or `{:error, reason}`,
  written for Joseph.
  """
  def rename(%Session{id: id}, from, to) when is_binary(from) and is_binary(to) do
    existing = Map.new(list(id), &{key(&1.name), &1})

    with {:ok, to} <- normalise(to),
         {:ok, source} <- known(existing, from),
         :ok <- different(source, to) do
      target = Map.get(existing, key(to))
      name = if target && target.id != source.id, do: target.name, else: to

      payload = %{from: source.name, to: name}

      case Sessions.append_event(id, %{type: "topic_renamed", payload: payload}) do
        {:ok, _event} ->
          messages = Enum.find_value(list(id), 0, &(key(&1.name) == key(name) && &1.count))

          {:ok,
           %{name: name, messages: messages, merged: target != nil and target.id != source.id}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  def rename(_session, _from, _to), do: {:error, "from and to must be topic names"}

  ## Moving messages

  @move_limit 50

  @doc "The most messages one `move/3` takes."
  def move_limit, do: @move_limit

  @doc """
  Files the messages `seqs` of the conversation `session` under `names`
  (one to `max_per_message/0` topics), for Joseph's `move_messages` tool.
  Unlike `tag_messages`, this replaces the topics a message has, whoever
  filed them, and files it as Joseph's, so the backfill leaves it alone
  and no weaker filing replaces it. It is one `topics_moved` event, which
  `project/1` applies and `rebuild/1` repeats. A `seq` that is not a
  message of the conversation (a message of Joseph's or one the user
  typed), a name that is not allowed or too many seqs refuse the whole
  call and change nothing. Returns `{:ok, %{moved: seqs, topics: names,
  created: names}}` or `{:error, reason}`, written for Joseph.
  """
  def move(%Session{id: id}, seqs, names) when is_list(seqs) and is_list(names) do
    seqs = Enum.uniq(seqs)

    cond do
      seqs == [] ->
        {:error, "seqs must name at least one message"}

      length(seqs) > @move_limit ->
        {:error, "move_messages takes #{@move_limit} messages at most"}

      not Enum.all?(seqs, &is_integer/1) ->
        {:error, "each seq must be an integer"}

      names == [] ->
        {:error, "give one to #{@max_per_message} topics"}

      true ->
        known = message_seqs(id, seqs)

        case Enum.reject(seqs, &MapSet.member?(known, &1)) do
          [] -> write_move(id, seqs, names)
          bad -> {:error, "not messages of this conversation: #{Enum.join(bad, ", ")}"}
        end
    end
  end

  def move(_session, _seqs, _names), do: {:error, "seqs and topics must be lists"}

  defp write_move(id, seqs, names) do
    with {:ok, names} <- resolve(id, names) do
      existing = names_by_key(id)
      created = Enum.reject(names, &Map.has_key?(existing, key(&1)))
      payload = %{moves: Enum.map(seqs, &%{seq: &1, topics: names}), source: "joseph"}

      case Sessions.append_event(id, %{type: "topics_moved", payload: payload}) do
        {:ok, _event} -> {:ok, %{moved: seqs, topics: names, created: created}}
        {:error, _reason} = error -> error
      end
    end
  end

  defp message_seqs(id, seqs) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^id and e.seq in ^seqs and
            (e.type == "user_notified" or (e.type == "input_queued" and e.sender == "user")),
        select: e.seq
    )
    |> MapSet.new()
  end

  # The names listed in a refusal, masked with today's rules: each was
  # checked when it was written, with the rules as they were then.
  defp shown(names), do: Enum.map_join(names, ", ", &Joseph.Secrets.masked/1)

  defp known(existing, from) do
    case Map.get(existing, from |> String.split() |> Enum.join(" ") |> key()) do
      nil ->
        names = existing |> Map.values() |> Enum.map(& &1.name) |> Enum.sort()

        {:error,
         "this conversation has no topic #{inspect(from)}. Its topics are: " <>
           if(names == [], do: "none yet", else: shown(names))}

      topic ->
        {:ok, topic}
    end
  end

  defp different(%{name: name}, name), do: {:error, "from and to are the same topic"}
  defp different(_source, _to), do: :ok

  ## Reading

  @doc """
  The topics of the conversation `session_id`, the most recently used
  first, each as `%{id, name, colour, count, last_seq}`: `count` is how
  many messages are filed under it and `last_seq` the newest of them.
  """
  def list(session_id) do
    Repo.all(
      from t in Topic,
        left_join: m in MessageTopic,
        on: m.topic_id == t.id,
        where: t.session_id == ^session_id,
        group_by: t.id,
        order_by: [desc: max(m.seq), desc: t.id],
        select: %{
          id: t.id,
          name: t.name,
          colour: t.colour,
          count: count(m.seq),
          last_seq: max(m.seq)
        }
    )
  end

  @doc "The topic `id` of the conversation `session_id`, or `nil`."
  def get(session_id, id) when is_integer(id),
    do: Repo.get_by(Topic, id: id, session_id: session_id)

  def get(_session_id, _id), do: nil

  @doc """
  The topics of the messages `seqs` of the conversation `session_id`, as a
  map from each `seq` that has any to a list of `%{id, name, colour,
  source}`.
  """
  def of_messages(_session_id, []), do: %{}

  def of_messages(session_id, seqs) when is_list(seqs) do
    Repo.all(
      from m in MessageTopic,
        join: t in Topic,
        on: t.id == m.topic_id,
        where: m.session_id == ^session_id and m.seq in ^seqs,
        order_by: [asc: m.seq, asc: m.inserted_at, asc: t.id],
        select: {m.seq, %{id: t.id, name: t.name, colour: t.colour, source: m.source}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Every filed message of the conversation, as `of_messages/2` gives them."
  def of_conversation(session_id) do
    Repo.all(
      from m in MessageTopic,
        join: t in Topic,
        on: t.id == m.topic_id,
        where: m.session_id == ^session_id,
        order_by: [asc: m.seq, asc: m.inserted_at, asc: t.id],
        select: {m.seq, %{id: t.id, name: t.name, colour: t.colour, source: m.source}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  ## The projection

  @doc """
  Writes the topic rows an event of Joseph's session files, in the
  caller's transaction. The session server calls it for each event of a
  session of kind `coordinator` as it inserts it. An event that files
  nothing changes nothing, and names that are not allowed are passed over
  rather than raised on, since a raise here would undo the event.
  """
  def project(%Event{type: "user_notified", session_id: id, seq: seq, payload: payload}) do
    names = strings(payload["topics"])
    # Older events have no `topics_source`: Joseph's then.
    source = if payload["topics_source"] in @sources, do: payload["topics_source"], else: "joseph"

    if names != [] do
      file(id, seq, names, source)

      for answer <- payload["answers"] || [],
          is_integer(answer),
          do: file(id, answer, names, source)

      # A task the message names that has no topics yet takes the message's,
      # unless they are only the default.
      for task_id <- strings(payload["tasks"]), source != "default", of_task(task_id) == [] do
        tag_task(task_id, names)
      end
    end

    :ok
  end

  def project(%Event{type: "reacted_to_user", session_id: id, payload: payload}) do
    names = strings(payload["topics"])
    message = payload["message"]
    source = if payload["topics_source"] in @sources, do: payload["topics_source"], else: "joseph"
    if names != [] and is_integer(message), do: file(id, message, names, source)
    :ok
  end

  def project(%Event{type: "topics_set", session_id: id, payload: payload}) do
    for %{"seq" => seq, "topics" => names} = filing <- List.wrap(payload["files"]),
        is_integer(seq) do
      source = if filing["source"] in @sources, do: filing["source"], else: "user"
      file(id, seq, strings(names), source)
    end

    :ok
  end

  def project(%Event{type: "topic_renamed", session_id: id, payload: payload}) do
    with %{"from" => from, "to" => to} when is_binary(from) and is_binary(to) <- payload,
         {:ok, to} <- normalise(to) do
      rename_rows(id, key(from), to)
    end

    :ok
  end

  # A move replaces whatever the message was filed under, whoever filed it.
  def project(%Event{type: "topics_moved", session_id: id, payload: payload}) do
    for %{"seq" => seq, "topics" => names} <- List.wrap(payload["moves"]), is_integer(seq) do
      move_rows(id, seq, strings(names))
    end

    :ok
  end

  # A reply to a message of Joseph's goes under that message's topics as
  # it sends, so it shows at once in the topic it was read in and is not
  # settled under General. Topics that only a default gave it are not
  # taken. Joseph's answer files it again, as `joseph`, which replaces them.
  # A reply to a question of an earlier conversation names a message that
  # is not in this one.
  def project(%Event{type: "input_queued", sender: "user", session_id: id, seq: seq} = event) do
    with %{message: original, conversation: nil} <- Joseph.Replies.of(event),
         tags when is_list(tags) <- Map.get(of_messages(id, [original]), original),
         [_ | _] = names <- for(tag <- tags, tag.source != "default", do: tag.name) do
      file(id, seq, names, "reply")
    end

    :ok
  end

  def project(_event), do: :ok

  defp move_rows(id, seq, names) do
    if Enum.any?(names, &match?({:ok, _}, normalise(&1))) do
      Repo.delete_all(from m in MessageTopic, where: m.session_id == ^id and m.seq == ^seq)
      file(id, seq, names, "joseph")
    end
  end

  # Moves the topic with key `from_key` to the name `to`. If another topic
  # of the conversation already has it, the two merge into that one.
  defp rename_rows(id, from_key, to) do
    to_key = key(to)
    topic = fn k -> Repo.get_by(Topic, session_id: id, key: k) end

    with %Topic{} = source <- topic.(from_key) do
      case topic.(to_key) do
        %Topic{id: target_id} when target_id != source.id ->
          merge_rows(id, source.id, target_id)
          Repo.delete!(source)

        _ ->
          source
          |> Ecto.Changeset.change(
            name: to,
            key: to_key,
            colour: renamed_colour(id, source, to_key)
          )
          |> Repo.update!()
      end
    end

    rename_task_rows(id, from_key, to)
  end

  # A rename keeps the topic's colour. A topic renamed to `default/0`
  # gives its colour up, and one renamed from it takes one then.
  defp renamed_colour(id, %Topic{colour: colour}, to_key) do
    cond do
      to_key == key(@default) -> nil
      colour == nil -> new_colour(id, to_key)
      true -> colour
    end
  end

  defp merge_rows(id, from_id, to_id) do
    kept =
      Map.new(
        Repo.all(
          from m in MessageTopic,
            where: m.session_id == ^id and m.topic_id == ^to_id,
            select: {m.seq, m.source}
        )
      )

    for m <-
          Repo.all(from m in MessageTopic, where: m.session_id == ^id and m.topic_id == ^from_id) do
      case Map.fetch(kept, m.seq) do
        {:ok, source} ->
          if rank(m.source) > rank(source) do
            Repo.update_all(
              from(t in MessageTopic,
                where: t.session_id == ^id and t.seq == ^m.seq and t.topic_id == ^to_id
              ),
              set: [source: m.source]
            )
          end

          Repo.delete_all(
            from t in MessageTopic,
              where: t.session_id == ^id and t.seq == ^m.seq and t.topic_id == ^from_id
          )

        :error ->
          Repo.update_all(
            from(t in MessageTopic,
              where: t.session_id == ^id and t.seq == ^m.seq and t.topic_id == ^from_id
            ),
            set: [topic_id: to_id]
          )
      end
    end
  end

  # The topics the conversation's tasks were given by name follow the rename.
  defp rename_task_rows(id, from_key, to) do
    to_key = key(to)

    rows =
      Repo.all(
        from t in TaskTopic,
          join: s in Session,
          on: s.id == t.session_id,
          where: s.parent_id == ^id and t.key == ^from_key,
          select: t.session_id
      )

    for task_id <- rows do
      Repo.delete_all(from t in TaskTopic, where: t.session_id == ^task_id and t.key == ^from_key)

      Repo.insert_all(
        TaskTopic,
        [%{session_id: task_id, name: to, key: to_key, inserted_at: DateTime.utc_now()}],
        on_conflict: :nothing
      )
    end
  end

  @doc """
  Writes the topic rows of the conversation `session_id` again from its
  log, as `project/1` wrote them. Returns `:ok`.
  """
  def rebuild(session_id) do
    Repo.transaction(fn ->
      Repo.delete_all(from m in MessageTopic, where: m.session_id == ^session_id)
      Repo.delete_all(from t in Topic, where: t.session_id == ^session_id)

      from(e in Event,
        where:
          e.session_id == ^session_id and
            e.type in [
              "input_queued",
              "user_notified",
              "reacted_to_user",
              "topics_set",
              "topic_renamed",
              "topics_moved"
            ],
        order_by: e.seq
      )
      |> Repo.all()
      |> Enum.each(&project/1)
    end)

    :ok
  end

  # Files message `seq` under `names` as `source`. A stronger source
  # replaces the weaker tags of the message, a weaker one changes nothing,
  # and one of the same strength adds to the tags, up to the cap.
  defp file(session_id, seq, names, source) do
    names = for name <- names, {:ok, name} <- [normalise(name)], do: name
    rank = rank(source)

    existing =
      Repo.all(
        from m in MessageTopic,
          where: m.session_id == ^session_id and m.seq == ^seq,
          select: {m.topic_id, m.source}
      )

    strongest = existing |> Enum.map(&rank(elem(&1, 1))) |> Enum.max(fn -> -1 end)

    cond do
      names == [] or rank < strongest ->
        :ok

      rank > strongest ->
        Repo.delete_all(
          from m in MessageTopic, where: m.session_id == ^session_id and m.seq == ^seq
        )

        insert_tags(session_id, seq, names, source, [])

      true ->
        insert_tags(session_id, seq, names, source, Enum.map(existing, &elem(&1, 0)))
    end
  end

  # Each tag is a microsecond later than the one before, so a message's
  # topics read back in the order they were given (`of_messages/2`), and
  # the first, which gives the message its colour, stays first.
  defp insert_tags(session_id, seq, names, source, kept) do
    now = DateTime.utc_now()
    room = @max_per_message - length(kept)

    rows =
      names
      |> Enum.map(&topic_id!(session_id, &1))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in kept))
      |> Enum.take(max(room, 0))
      |> Enum.with_index()
      |> Enum.map(fn {topic_id, index} ->
        %{
          session_id: session_id,
          seq: seq,
          topic_id: topic_id,
          source: source,
          inserted_at: DateTime.add(now, index, :microsecond)
        }
      end)

    Repo.insert_all(MessageTopic, rows, on_conflict: :nothing)
    :ok
  end

  # The topic of the conversation with the name's key, made with its colour
  # when there is none. The session server writes one event at a time, so
  # nothing can make the same topic between the read and the insert.
  defp topic_id!(session_id, name) do
    key = key(name)

    case Repo.one(
           from t in Topic, where: t.session_id == ^session_id and t.key == ^key, select: t.id
         ) do
      nil ->
        topic = %Topic{
          session_id: session_id,
          name: name,
          key: key,
          colour: new_colour(session_id, key)
        }

        Repo.insert!(topic).id

      id ->
        id
    end
  end

  @doc """
  The colour a new topic with the key `key` takes in the conversation
  `session_id`: the one the fewest of its topics have, the lowest number
  on a tie, or `nil` for `default/0`. It reads only the conversation's
  topics, which the log alone decides, so a rebuild gives the same.
  """
  def new_colour(session_id, key) do
    if key == key(@default) do
      nil
    else
      used =
        Repo.all(
          from t in Topic,
            where: t.session_id == ^session_id and not is_nil(t.colour),
            group_by: t.colour,
            select: {t.colour, count(t.id)}
        )
        |> Map.new()

      Enum.min_by(1..@palette, &Map.get(used, &1, 0))
    end
  end

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_other), do: []

  ## A message sent in a topic view

  @doc """
  Adds the topic a message from the user was sent in to what the agent is
  given, after `Joseph.Attachments.prepare/1`: a `<joseph-topic>` line
  after the body, which only the server writes, since any
  `<joseph-topic` in the text is made to begin `&lt;`. It is a hint for
  Joseph's agent, which chooses the topics of its answer, and so of the
  message, itself: the view never files a message. The `input_queued`
  event keeps the topic as `topic` (`payload/2`), which the dashboard
  uses to show the user a message they sent in a view before Joseph has
  filed it. A topic that is not a valid name is dropped.
  """
  def prepare(%{body: body, sender: "user"} = attrs) when is_binary(body) do
    escaped = escape(body)

    case attrs[:topic] && normalise(attrs[:topic]) do
      {:ok, topic} ->
        attrs
        |> Map.put(:topic, topic)
        |> Map.put(:text, attrs[:text] || body)
        |> Map.put(:body, escaped <> "\n\n<joseph-topic>#{topic}</joseph-topic>")

      _none ->
        attrs = Map.delete(attrs, :topic)

        if escaped == body,
          do: attrs,
          else: attrs |> Map.put(:text, attrs[:text] || body) |> Map.put(:body, escaped)
    end
  end

  def prepare(attrs), do: Map.delete(attrs, :topic)

  defp escape(text), do: String.replace(text, "<joseph-topic", "&lt;joseph-topic")

  @doc "Adds the topic `prepare/1` kept to the payload of an `input_queued` event."
  def payload(payload, %{topic: topic}) when is_binary(topic), do: Map.put(payload, :topic, topic)
  def payload(payload, _attrs), do: payload

  ## Settling

  @doc """
  Files under `default/0` each message the user sent to the conversation
  in use between an hour and `grace/0` before `now` that nothing has filed,
  with one `topics_set` event. A later filing from Joseph or the user
  replaces it. Returns the `seq` of each message it filed.
  """
  def settle(now \\ DateTime.utc_now()) do
    case Sessions.coordinator() do
      nil -> []
      %Session{id: id} -> settle(id, now)
    end
  end

  defp settle(id, now) do
    until = DateTime.add(now, -grace(), :millisecond)
    since = DateTime.add(now, -@settle_window, :millisecond)

    seqs =
      Repo.all(
        from e in Event,
          left_join: m in MessageTopic,
          on: m.session_id == e.session_id and m.seq == e.seq,
          where:
            e.session_id == ^id and e.type == "input_queued" and e.sender == "user" and
              e.inserted_at <= ^until and e.inserted_at >= ^since and is_nil(m.seq) and
              is_nil(fragment("json_extract(?, '$.reaction')", e.payload)),
          order_by: e.seq,
          select: e.seq
      )

    files = for seq <- seqs, do: %{seq: seq, topics: [@default], source: "default"}

    case files != [] and
           Sessions.append_event(id, %{type: "topics_set", payload: %{files: files}}) do
      {:ok, _event} -> seqs
      _ -> []
    end
  end
end
