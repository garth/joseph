defmodule Joseph.SandboxAttachmentsTest do
  # When the files attached to a message reach the sandbox of the task the
  # message was sent to: once the agent is known to have the message, and
  # not before. `Joseph.SandboxTest` has how they are put there.
  use Joseph.DataCase

  import Joseph.AttachmentFixtures
  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.Sessions.Server
  alias Joseph.{Paths, Repo, Sessions, Tasks}

  @usable usable?()

  setup do
    stop_sessions_on_exit()
    clear_uploads_on_exit()
    Fake.observe()
    :ok
  end

  # A task whose agent runs in the sandbox and waits for a message. The
  # row says so and the task's process starts again to read it. Nothing
  # is launched, so no bubblewrap is needed.
  defp sandboxed_task do
    session = create_session(%{harness: "claude-code"})

    session
    |> Ecto.Changeset.change(sandbox: true, native_session_id: "native")
    |> Repo.update!()

    restart(session)
    on_exit(fn -> File.rm_rf!(sandbox_of(session)) end)
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, _} = Sessions.set_status(session.id, "running")
    :ok = Sessions.signal(session.id, "turn_ended")
    Sessions.get_session(session.id)
  end

  defp sandbox_of(session), do: Path.join(Paths.get(:sandboxes), session.id)

  # Where the task sees the file, and the folder that holds it there.
  defp folder_in(session, attachment),
    do: Path.join([sandbox_of(session), "attachments", attachment.id])

  defp seen(session, attachment),
    do: Path.join(folder_in(session, attachment), attachment.stored_name)

  defp pid(session), do: GenServer.whereis(Server.via(session.id))

  # Stops the task's process and starts it again, by hand: a kill would
  # count against the few restarts the supervisor allows, which other
  # tests use as well.
  defp restart(session) do
    # It has finished reading the database before it is stopped.
    :sys.get_state(pid(session))
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid(session))
    # The registry drops the old process a moment after it stops.
    wait_until(fn -> Registry.lookup(Joseph.Sessions.Registry, session.id) == [] end)
    {:ok, pid} = Sessions.ensure_started(session.id)
    :sys.get_state(pid)
  end

  # Sends a message with one file, and gives the file and the input.
  defp send_with_file(session, body, name) do
    file = attach(session.id, name, "the text of #{name}")

    {:ok, input} =
      Sessions.send_input(session.id, %{body: body, sender: "user", attachments: [file]})

    {file, input}
  end

  # The state of the message that begins with `text`: the server writes
  # what was attached under the words that were sent.
  defp state_of(session, text), do: input_of(session, text).state

  defp input_of(session, text),
    do: Enum.find(Sessions.list_inputs(session.id), &String.starts_with?(&1.body, text))

  defp check(session) do
    send(pid(session), :check_agent)
    :sys.get_state(pid(session))
  end

  test "a delivered message's files are there, and a held one's only once it is delivered" do
    task = sandboxed_task()
    id = task.id

    {first, _input} = send_with_file(task, "first", "first.txt")
    assert_received {:harness, :send, ^id, "first" <> _}
    assert state_of(task, "first") == "delivered"
    assert File.read!(seen(task, first)) == "the text of first.txt"

    :ok = Sessions.signal(id, "turn_ended")
    Fake.hold_send(:dialog)
    {held, _input} = send_with_file(task, "later", "held.txt")
    assert_received {:harness, :send, ^id, "later" <> _}
    assert state_of(task, "later") == "queued"
    refute File.exists?(folder_in(task, held))

    # Tried again and held again: still nothing.
    check(task)
    refute File.exists?(folder_in(task, held))

    Fake.hold_send(nil)
    check(task)
    assert state_of(task, "later") == "delivered"
    assert File.read!(seen(task, held)) == "the text of held.txt"
  end

  test "a message cancelled while it is held gives its files to nobody" do
    task = sandboxed_task()
    id = task.id

    Fake.hold_send(:dialog)
    {held, input} = send_with_file(task, "never", "never.txt")
    assert_received {:harness, :send, ^id, "never" <> _}
    assert {:ok, _} = Sessions.cancel_input(id, input.seq)

    Fake.hold_send(nil)
    {next, _input} = send_with_file(task, "next", "next.txt")
    assert_received {:harness, :send, ^id, "next" <> _}
    assert state_of(task, "next") == "delivered"

    assert File.exists?(seen(task, next))
    refute File.exists?(folder_in(task, held))
  end

  test "an agent in the middle of a turn has the files of what it took, not of what it held" do
    task = sandboxed_task()
    id = task.id
    Fake.mid_turn(true)
    {:ok, _} = Sessions.send_input(id, %{body: "work", sender: "user"})
    assert Sessions.get_session(id).status == "running"

    {taken, _input} = send_with_file(task, "taken", "taken.txt")
    assert_received {:harness, :interject, ^id, "taken" <> _}
    assert state_of(task, "taken") == "sent"
    assert File.exists?(seen(task, taken))

    Fake.hold(:dialog)
    {held, _input} = send_with_file(task, "held", "held.txt")
    assert_received {:harness, :interject, ^id, "held" <> _}
    assert state_of(task, "held") == "queued"
    refute File.exists?(folder_in(task, held))
  end

  @tag :capture_log
  test "a message that may not have arrived gives its files once the agent says it has it" do
    task = sandboxed_task()
    id = task.id

    Fake.unsure(true)
    {file, _input} = send_with_file(task, "perhaps", "perhaps.txt")
    assert state_of(task, "perhaps") == "unconfirmed"
    refute File.exists?(folder_in(task, file))

    prompt = input_of(task, "perhaps").body
    :ok = Sessions.signal(id, "turn_started", %{"prompt" => prompt})
    assert state_of(task, "perhaps") == "delivered"
    assert File.exists?(seen(task, file))
  end

  @tag :capture_log
  test "a task whose files cannot be put in its sandbox fails, and says so" do
    task = sandboxed_task()
    id = task.id

    # Something that is no folder is where the files go.
    File.mkdir_p!(sandbox_of(task))
    File.write!(Path.join(sandbox_of(task), "attachments"), "")

    {_file, _input} = send_with_file(task, "with a file", "lost.txt")
    assert_received {:harness, :send, ^id, "with a file" <> _}

    assert Sessions.get_session(id).status == "failed"

    assert [reason] =
             for(
               e <- Sessions.list_events(id),
               e.type == "harness_error",
               do: e.payload["reason"]
             )

    assert reason =~ "could not be put in this task's sandbox"
    assert_received {:harness, :stop, ^id, _}

    # A message with no file needs nothing put there.
    other = sandboxed_task()
    File.mkdir_p!(sandbox_of(other))
    File.write!(Path.join(sandbox_of(other), "attachments"), "")
    {:ok, _} = Sessions.send_input(other.id, %{body: "plain", sender: "user"})
    assert Sessions.get_session(other.id).status == "running"
  end

  test "after a restart the files of delivered messages are put back" do
    task = sandboxed_task()
    {file, _input} = send_with_file(task, "first", "first.txt")
    assert state_of(task, "first") == "delivered"

    # As after a server that stopped once the message was delivered and
    # before its files were there.
    File.rm_rf!(folder_in(task, file))

    restart(task)
    assert File.read!(seen(task, file)) == "the text of first.txt"
  end

  test "a task outside the sandbox has no such folder" do
    session = create_session(%{harness: "claude-code"})
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, _} = Sessions.set_status(session.id, "running")
    :ok = Sessions.signal(session.id, "turn_ended")
    on_exit(fn -> File.rm_rf!(sandbox_of(session)) end)

    {_file, _input} = send_with_file(session, "first", "first.txt")
    assert state_of(session, "first") == "delivered"
    refute File.exists?(sandbox_of(session))
  end

  describe "before an agent is started or resumed" do
    setup do
      set_up()
      Fake.sandbox(true)
      write_policy("sandbox:\n  workspaces:\n    scratch: on\n")
      %{joseph: running_session(%{kind: "coordinator", name: "coordinator"})}
    end

    @tag :capture_log
    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "the files of a message cancelled since an earlier try are taken away", context do
      {:ok, task} = Tasks.start_task(context.joseph, %{brief: "the brief"})
      id = task.id
      assert_receive {:harness, :start, ^id, _brief}
      assert Sessions.get_session(id).sandbox
      :ok = Sessions.signal(id, "turn_ended")

      # The agent has gone, and the terminal does not answer when it is
      # resumed with the message.
      Fake.exited(true)
      Fake.times_out([:resume])
      {dropped, input} = send_with_file(task, "dropped", "dropped.txt")
      assert_receive {:harness, :resume, ^id, "dropped" <> _}
      assert state_of(task, "dropped") == "queued"
      # The launch that was tried had the files ready for the agent.
      assert File.exists?(seen(task, dropped))

      assert {:ok, _} = Sessions.cancel_input(id, input.seq)
      Fake.times_out([])
      {kept, _input} = send_with_file(task, "kept", "kept.txt")
      assert_receive {:harness, :resume, ^id, "kept" <> _}
      :sys.get_state(pid(task))
      assert state_of(task, "kept") == "delivered"

      assert File.exists?(seen(task, kept))
      refute File.exists?(folder_in(task, dropped))
    end

    @tag :capture_log
    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "a start that is tried again begins with nothing left from the try before", context do
      Fake.times_out([:start])
      {:ok, task} = Tasks.start_task(context.joseph, %{brief: "the brief"})
      id = task.id
      assert_receive {:harness, :start, ^id, _brief}
      :sys.get_state(pid(task))

      left = Path.join([sandbox_of(task), "attachments", Ecto.UUID.generate()])
      File.mkdir_p!(left)
      File.write!(Path.join(left, "old.txt"), "old")

      Fake.times_out([])
      check(task)
      assert_receive {:harness, :start, ^id, _brief}
      refute File.exists?(left)
    end
  end

  defp wait_until(fun, tries \\ 1_000) do
    unless fun.() do
      if tries == 0, do: flunk("the wait ran out")
      Process.sleep(5)
      wait_until(fun, tries - 1)
    end
  end
end
