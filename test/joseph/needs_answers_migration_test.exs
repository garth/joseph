defmodule Joseph.NeedsAnswersMigrationTest do
  # The migration that adds the table of answers, run on a database of its
  # own with what the release before it left there.
  use ExUnit.Case, async: false

  alias Joseph.Needs.Answer
  alias Joseph.Needs.Need
  alias Joseph.Repo

  @before 20_270_126_100_000
  @answers 20_270_129_090_000
  @joseph "00000000-0000-4000-8000-000000000001"
  @earlier "00000000-0000-4000-8000-000000000002"
  @task "00000000-0000-4000-8000-000000000003"

  # The module of a migration that `mix test` has just run is defined again.
  setup do
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)
    path = Path.join(System.tmp_dir!(), "needs-#{System.unique_integer([:positive])}.db")

    {:ok, repo} =
      Repo.start_link(
        name: nil,
        database: path,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false
      )

    before = Repo.put_dynamic_repo(repo)

    on_exit(fn ->
      Repo.put_dynamic_repo(before)
      for ending <- ["", "-wal", "-shm"], do: File.rm(path <> ending)
    end)

    migrate(repo, :up, to: @before)
    session(@joseph, "coordinator", "running")
    session(@earlier, "coordinator", "archived")
    {:ok, repo: repo}
  end

  defp migrate(repo, direction, opts) do
    path = Ecto.Migrator.migrations_path(Repo)
    Ecto.Migrator.run(Repo, path, direction, opts ++ [dynamic_repo: repo, log: false])
  end

  defp insert(table, values) do
    {columns, values} = Enum.unzip(values)
    marks = Enum.map_join(columns, ", ", fn _ -> "?" end)
    Repo.query!("INSERT INTO #{table} (#{Enum.join(columns, ", ")}) VALUES (#{marks})", values)
  end

  defp at(n) do
    ~U[2027-01-03 09:00:00.000000Z] |> DateTime.add(n) |> DateTime.to_iso8601()
  end

  defp session(id, kind, status, parent \\ nil) do
    insert("sessions",
      id: id,
      kind: kind,
      status: status,
      parent_id: parent,
      origin: "user",
      priority: 0,
      created_at: at(0),
      updated_at: at(0)
    )
  end

  defp event(session, seq, type, payload) do
    insert("events",
      session_id: session,
      seq: seq,
      type: type,
      sender: "user",
      payload: Jason.encode!(payload),
      inserted_at: at(seq)
    )
  end

  # A question of Joseph's in `session`, as message `seq`.
  defp question(session, seq, task \\ nil) do
    event(session, seq, "user_notified", %{message: "Question #{seq} in full?"})

    insert("needs",
      id: Ecto.UUID.generate(),
      session_id: session,
      seq: seq,
      kind: "question",
      title: "Question #{seq}",
      task_id: task,
      waits: if(task, do: 1, else: 0),
      inserted_at: at(seq)
    )
  end

  # An input `number` of `session`, whose event is number `seq`.
  defp input(session, seq, number, state, sender, about) do
    event(session, seq, "input_queued", Map.merge(%{input_seq: number, body: "Yes"}, about))

    insert("inputs",
      session_id: session,
      seq: number,
      sender: sender,
      body: "Yes",
      state: state,
      idempotency_key: "key-#{session}-#{number}",
      inserted_at: at(seq),
      updated_at: at(seq)
    )
  end

  # What the release before wrote when the user answered message `seq`.
  defp answered(session, seq, how, chosen \\ nil) do
    Repo.query!(
      "UPDATE needs SET settled_at = ?, settled_how = ?, answer = 'Yes', chosen = ? " <>
        "WHERE session_id = ? AND seq = ?",
      [at(3600), how, chosen, session, seq]
    )
  end

  defp need(session, seq), do: Repo.get_by!(Need, session_id: session, seq: seq)

  defp answers do
    for answer <- Repo.all(Answer), into: %{}, do: {answer.key, answer}
  end

  test "an answer on its way keeps its question off the list, and one in doubt gives it back",
       %{repo: repo} do
    for seq <- 1..5, do: question(@joseph, seq)
    # A button, and a reply to message 1 of the conversation before, which
    # has the number of a message in this one.
    input(@joseph, 11, 1, "queued", "user", %{reaction: %{message: 2, emoji: "👍"}})
    answered(@joseph, 2, "answered", "👍")
    question(@earlier, 1)
    input(@joseph, 12, 2, "sent", "user", %{reply_to: %{session: @earlier, message: 1}})
    answered(@earlier, 1, "replied")
    input(@joseph, 13, 3, "unconfirmed", "user", %{reply_to: %{message: 3}})
    answered(@joseph, 3, "replied")
    input(@joseph, 14, 4, "delivered", "user", %{reply_to: %{message: 4}})
    answered(@joseph, 4, "replied")

    assert migrate(repo, :up, to: @answers) |> List.last() == @answers

    assert %{
             "question:#{@joseph}:2" => button,
             "question:#{@earlier}:1" => reply,
             "question:#{@joseph}:3" => doubtful
           } = found = answers()

    assert map_size(found) == 3

    assert %{state: "answered", input_seq: 1, chosen: "👍", delivered_at: nil} = button
    assert button.question == "Question 2 in full?"
    assert %{state: "answered", input_seq: 2, session_id: @joseph} = reply
    assert %{state: "unclear", input_seq: 3, words: "Yes"} = doubtful

    assert need(@joseph, 1).settled_at == nil
    assert need(@joseph, 1).keys == ["question:#{@joseph}:1"]
    assert need(@joseph, 3).settled_at == nil
    # An answer that is lost later opens the questions settled at its time.
    assert need(@joseph, 2).settled_at == button.inserted_at
    assert need(@joseph, 4).settled_how == "replied"
  end

  test "a task's question and Joseph's about it are one matter, with the answer sent to the task",
       %{repo: repo} do
    session(@task, "worker", "waiting_input", @joseph)
    event(@task, 1, "input_requested", %{question: "Which tag?"})
    event(@task, 2, "status_changed", %{to: "running"})
    input(@task, 3, 1, "queued", "session/#{@joseph}", %{})
    event(@task, 4, "input_requested", %{question: "Which branch?"})
    question(@joseph, 5, @task)

    migrate(repo, :up, to: @answers)
    key = "task:#{@task}:4"
    assert need(@joseph, 5).keys == ["question:#{@joseph}:5", key]
    # What was sent before the question is no answer to it.
    assert answers() == %{}

    migrate(repo, :down, to: @answers)
    input(@task, 6, 2, "queued", "session/#{@joseph}", %{})
    migrate(repo, :up, to: @answers)
    assert %{^key => %{input_seq: 2, question: "Which branch?", state: "answered"}} = answers()
  end

  test "an answer to Joseph that is on its way is the waiting task's answer too", %{repo: repo} do
    session(@task, "worker", "waiting_input", @joseph)
    event(@task, 1, "input_requested", %{question: "Which tag?"})
    question(@joseph, 2, @task)
    answered(@joseph, 2, "task")
    event(@task, 4, "input_requested", %{question: "Which branch?"})
    question(@joseph, 5, @task)
    input(@joseph, 6, 1, "queued", "user", %{reaction: %{message: 5, emoji: "👍"}})
    answered(@joseph, 5, "answered", "👍")

    migrate(repo, :up, to: @answers)
    keys = ["question:#{@joseph}:5", "task:#{@task}:4"]
    assert need(@joseph, 5).keys == keys
    assert Enum.sort(Map.keys(answers())) == keys
    assert Enum.all?(Map.values(answers()), &(&1.state == "answered" and &1.input_seq == 1))
    # The question before it was about the one the task asked then.
    assert need(@joseph, 2).keys == ["question:#{@joseph}:2", "task:#{@task}:1"]
  end

  test "undone and made again it keeps every answer, with what happened in between", %{repo: repo} do
    for seq <- 1..4, do: question(@joseph, seq)

    for seq <- 1..4 do
      input(@joseph, 10 + seq, seq, "queued", "user", %{reply_to: %{message: seq}})
      answered(@joseph, seq, "replied")
    end

    migrate(repo, :up, to: @answers)
    assert map_size(answers()) == 4

    assert migrate(repo, :down, to: @answers) == [@answers]
    %{rows: columns} = Repo.query!("PRAGMA table_info(needs)")
    refute Enum.any?(columns, fn [_cid, name | _] -> name in ~w(keys head owed) end)

    # The release from before delivers one, loses one and doubts one.
    for {seq, state} <- [{2, "delivered"}, {3, "cancelled"}, {4, "unconfirmed"}],
        do: Repo.query!("UPDATE inputs SET state = ? WHERE seq = ?", [state, seq])

    migrate(repo, :up, to: @answers)

    assert %{
             "question:#{@joseph}:1" => %{state: "answered", delivered_at: nil},
             "question:#{@joseph}:2" => %{state: "answered", delivered_at: %DateTime{}},
             "question:#{@joseph}:3" => %{state: "unclear"},
             "question:#{@joseph}:4" => %{state: "unclear"}
           } = answers()

    assert Enum.map(1..4, &(need(@joseph, &1).settled_at != nil)) == [true, true, false, false]
  end

  test "is quick with a long history", %{repo: repo} do
    session(@task, "worker", "waiting_input", @joseph)

    for session <- [@joseph, @task] do
      Repo.query!(
        """
        WITH RECURSIVE n(seq) AS (SELECT 100 UNION ALL SELECT seq + 1 FROM n WHERE seq < 100000)
        INSERT INTO events (session_id, seq, type, sender, payload, inserted_at)
        SELECT ?1, seq, 'task_progress', 'server', '{"message":"Working on it"}', ?2 FROM n
        """,
        [session, at(1)]
      )
    end

    for seq <- 1..9, do: question(@joseph, seq)

    for seq <- 1..9 do
      input(@joseph, 200_000 + seq, seq, "queued", "user", %{reply_to: %{message: seq}})
      answered(@joseph, seq, "replied")
    end

    {took, _} = :timer.tc(fn -> migrate(repo, :up, to: @answers) end)
    assert map_size(answers()) == 9
    assert took < 5_000_000
  end
end
