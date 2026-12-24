defmodule Joseph.History.MasksTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [running_session: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.History
  alias Joseph.History.{Mask, Masker, Masks}
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Tasks

  setup do
    Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  defp joseph(session), do: Sessions.get_session(session.id)

  defp say(session, text, opts \\ []) do
    {:ok, event} = Tasks.notify_user(joseph(session), text, opts[:about] || [], opts[:reactions])
    event
  end

  defp tell(text) do
    {:ok, _input} = Coordinator.send_message(text)
    session = Sessions.coordinator()
    :ok = Sessions.signal(session.id, "turn_ended")
    session
  end

  defp masks(session_id),
    do: Repo.all(from m in Mask, where: m.session_id == ^session_id, order_by: m.seq)

  defp reset do
    {:ok, session} = Coordinator.restart()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  describe "a masked copy" do
    test "is made for each of Joseph's events of the types an agent reads, and no other", %{
      session: session
    } do
      tell("Deploy with GH_TOKEN=abc123 please")
      say(session, "Done, the password: hunter2 is set")

      assert Masks.sweep() > 0
      copies = masks(session.id)
      assert Enum.map(copies, & &1.kind) |> Enum.sort() == ["joseph", "user"]

      user = Enum.find(copies, &(&1.kind == "user"))
      assert user.payload["text"] == "Deploy with GH_TOKEN=[redacted] please"
      assert user.folded == History.fold(user.payload["text"])
      assert user.version == Masks.version()
      assert user.withheld == nil

      joseph = Enum.find(copies, &(&1.kind == "joseph"))
      assert joseph.payload["message"] == "Done, the password: [redacted]"

      # The log itself is not changed.
      event = Repo.get_by!(Event, session_id: session.id, seq: joseph.seq)
      assert event.payload["message"] =~ "hunter2"

      # A sweep with nothing to do does nothing.
      assert Masks.sweep() == 0
    end

    test "is not made for a worker's events" do
      worker = running_session()
      {:ok, _} = Sessions.send_input(worker.id, %{body: "GH_TOKEN=abc123", sender: "user"})

      Masks.sweep()
      assert masks(worker.id) == []
    end

    test "holds only the fields an agent is given, every string masked", %{session: session} do
      {:ok, event} =
        Sessions.append_event(session.id, %{
          type: "user_notified",
          sender: "session/" <> session.id,
          payload: %{
            message: "Pick one",
            projects: ["api_key=s3cret"],
            reactions: [%{emoji: "👍", label: "password=hunter2"}],
            tasks: ["a-task"],
            unlisted: "GH_TOKEN=abc123"
          }
        })

      Masks.sweep()

      [copy] =
        Repo.all(from m in Mask, where: m.session_id == ^session.id and m.seq == ^event.seq)

      assert Map.keys(copy.payload) |> Enum.sort() == ["message", "projects", "reactions"]
      assert copy.payload["projects"] == ["api_key=[redacted]"]
      assert [%{"emoji" => "👍", "label" => "password=[redacted]"}] = copy.payload["reactions"]
      assert copy.sender == event.sender
    end

    test "masks a report's sender and keeps no field it was not told to", %{session: session} do
      token = "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"

      {:ok, _} =
        Sessions.send_input(session.id, %{body: "Fired", sender: "schedule/#{token}"})

      Masks.sweep()
      [copy] = session.id |> masks() |> Enum.filter(&(&1.kind == "report"))
      assert copy.payload == %{"body" => "Fired"}
      assert copy.sender == "schedule/[redacted]"
    end

    test "withholds a text too long to scan, and says why", %{session: session} do
      long = String.duplicate("a", Joseph.Secrets.max_bytes() + 1)
      say(session, long)

      Masks.sweep()
      [copy] = session.id |> masks() |> Enum.filter(&(&1.kind == "joseph"))
      assert copy.withheld == "too_large"
      assert copy.payload["message"] =~ "[withheld: too long to check for secrets"

      {:ok, %{entries: entries}} = History.read(1)
      assert Enum.any?(entries, &(&1.text =~ "[withheld: too long"))
    end
  end

  describe "reads fail closed" do
    test "a message with no copy is given as pending, and no search finds it", %{
      session: session
    } do
      tell("Use GH_TOKEN=abc123 for the backup")
      say(session, "The backup is fine")

      {:ok, %{entries: entries}} = History.read(1)
      assert Enum.map(entries, & &1.text) == [Masks.pending(), Masks.pending()]
      refute Enum.any?(entries, &(&1.text =~ "abc123"))
      assert {:ok, %{hits: []}} = History.search("backup")
      assert History.get(1).masked_title == Masks.pending()

      Masks.sweep()
      {:ok, %{entries: entries}} = History.read(1)

      assert Enum.map(entries, & &1.text) == [
               "Use GH_TOKEN=[redacted] for the backup",
               "The backup is fine"
             ]

      assert {:ok, %{hits: [_, _]}} = History.search("backup")
    end

    test "a copy made under other rules is not read until it is made again", %{session: session} do
      say(session, "The backup is fine")
      Masks.sweep()

      Repo.update_all(from(m in Mask, where: m.session_id == ^session.id), set: [version: "old"])
      {:ok, %{entries: [entry]}} = History.read(1)
      assert entry.text == Masks.pending()
      assert {:ok, %{hits: []}} = History.search("backup")

      assert Masks.sweep() == 1
      {:ok, %{entries: [entry]}} = History.read(1)
      assert entry.text == "The backup is fine"
    end

    test "a reaction with no copy is not shown", %{session: session} do
      event = say(session, "Pick", reactions: [%{"emoji" => "👍", "label" => "yes"}])
      {:ok, _} = Joseph.Reactions.choose(Sessions.coordinator(), event.seq, "👍", %{})

      {:ok, %{entries: [entry]}} = History.read(1)
      refute Map.has_key?(entry, :reaction)

      Masks.sweep()
      {:ok, %{entries: [entry]}} = History.read(1)
      assert entry.reaction == "👍 yes"
    end
  end

  describe "a sweep" do
    test "masks the newest conversation first, the newest event first in each", %{
      session: first
    } do
      say(first, "first conversation")
      second = reset()
      newest = say(second, "second conversation")

      {:more, _cursor, 1, 0} = Masks.step(Masks.cursor(), 1)
      assert [%Mask{seq: seq}] = masks(second.id)
      assert seq == newest.seq
      assert masks(first.id) == []
    end
  end

  describe "when something fails" do
    @describetag capture_log: true

    # An event of Joseph's whose message is not text, which the projection
    # cannot turn into a copy. Nothing writes one now; it stands in for any
    # fault inside the making of one copy.
    defp unreadable(session) do
      {:ok, event} =
        Sessions.append_event(session.id, %{
          type: "user_notified",
          sender: "session/" <> session.id,
          payload: %{message: %{"secret" => "zebra-77"}}
        })

      event
    end

    test "an event whose copy cannot be made holds up no other, and reads withheld", %{
      session: first
    } do
      say(first, "An ordinary message, password: hunter2")
      second = reset()
      bad = unreadable(second)

      start_supervised!({Masker, enabled: true, sweep_every: nil})
      assert :ok = Masker.sync()

      {:ok, %{entries: entries}} = History.read(1)
      assert Enum.map(entries, & &1.text) == ["An ordinary message, password: [redacted]"]

      copy = Repo.get_by!(Mask, session_id: second.id, seq: bad.seq)
      assert copy.withheld == "error"
      assert copy.payload == %{"message" => "[withheld: could not be checked for secrets]"}
      refute inspect(copy) =~ "zebra"

      {:ok, %{entries: entries}} = History.read(2)
      assert Enum.map(entries, & &1.text) == ["[withheld: could not be checked for secrets]"]
    end

    test "a batch the database refuses is written again one row at a time", %{session: session} do
      events = for n <- 1..3, do: say(session, "message #{n}")
      [_, refused, _] = events

      insert = fn rows ->
        if Enum.any?(rows, &(&1.seq == refused.seq)), do: raise("refused")
        Repo.insert_all(Mask, rows)
      end

      result = Masks.write(events, insert: insert)
      assert result.kept == 2
      assert result.failed == [refused]

      assert session.id |> masks() |> Enum.map(& &1.seq) ==
               Enum.map(events -- [refused], & &1.seq)
    end

    test "a database that refuses every row is given up on after three", %{session: session} do
      events = for n <- 1..6, do: say(session, "message #{n}")
      test = self()

      insert = fn rows ->
        send(test, :tried)
        raise "busy #{length(rows)}"
      end

      assert %{kept: 0, failed: failed} = Masks.write(events, insert: insert)
      assert length(failed) == 6
      # The batch, then three rows.
      for _ <- 1..4, do: assert_received(:tried)
      refute_received :tried
    end

    test "a copy withheld because its scan ran out of time is made again by the next sweep", %{
      session: session
    } do
      event = say(session, "The backup is fine")
      Masks.sweep()

      Repo.update_all(from(m in Mask, where: m.seq == ^event.seq and m.session_id == ^session.id),
        set: [withheld: "timeout", payload: %{"message" => "[withheld: could not be checked]"}]
      )

      assert Masks.sweep() == 1
      copy = Repo.get_by!(Mask, session_id: session.id, seq: event.seq)
      assert copy.withheld == nil
      assert copy.payload["message"] == "The backup is fine"

      # A text too long to scan is withheld again on every try, so it is
      # not tried again.
      Repo.update_all(from(m in Mask, where: m.seq == ^event.seq and m.session_id == ^session.id),
        set: [withheld: "too_large"]
      )

      assert Masks.sweep() == 0
    end

    test "a live copy that cannot be written is tried again soon", %{session: session} do
      {:ok, failures} = Agent.start_link(fn -> 2 end)

      write = fn events ->
        if Agent.get_and_update(failures, &{&1, &1 - 1}) > 0,
          do: raise("busy"),
          else: Masks.write(events)
      end

      start_supervised!(
        {Masker, enabled: true, sweep_every: nil, write: write, retry_backoff: [10, 10, 10]}
      )

      :ok = Masker.sync()
      event = say(session, "after, token: abc")

      assert eventually(fn -> Repo.get_by(Mask, session_id: session.id, seq: event.seq) end)
      assert :ok = Masker.sync()
    end

    test "says so when a live copy could not be written at all", %{session: session} do
      start_supervised!(
        {Masker,
         enabled: true,
         sweep_every: nil,
         retry_sweep: nil,
         write: fn _events -> raise "busy" end,
         retry_backoff: [5]}
      )

      :ok = Masker.sync()
      event = say(session, "after, token: abc")

      assert eventually(fn -> Masker.sync() == {:error, :incomplete} end)
      assert Repo.get_by(Mask, session_id: session.id, seq: event.seq) == nil
    end

    test "a step that keeps failing is passed over, and the older conversations are masked", %{
      session: first
    } do
      say(first, "first conversation")
      second = reset()
      say(second, "second conversation")

      step = fn
        %{sessions: [id | _]}, _batch when id == second.id -> raise "busy"
        cursor, batch -> Masks.step(cursor, batch)
      end

      start_supervised!(
        {Masker,
         enabled: true, sweep_every: nil, retry_sweep: nil, step: step, step_backoff: [1, 1, 1]}
      )

      assert {:error, :incomplete} = Masker.sync()
      assert [%Mask{kind: "joseph"}] = masks(first.id)
      assert masks(second.id) == []
    end
  end

  # Review of PR #172: the sweeps that follow a failure, and the limits on
  # trying again.
  describe "after a failure" do
    @describetag capture_log: true

    # A text with many names of secrets, which takes the scanner some
    # milliseconds, so that a deadline of 0 always passes first.
    defp slow_text, do: String.duplicate("token: abc password: def\n", 4_000)

    test "an incomplete sweep is followed by another soon, which finishes the work", %{
      session: first
    } do
      say(first, "first conversation")
      second = reset()
      say(second, "second conversation")
      {:ok, failing} = Agent.start_link(fn -> true end)

      step = fn
        %{sessions: [id | _]} = cursor, batch when id == second.id ->
          if Agent.get(failing, & &1), do: raise("busy"), else: Masks.step(cursor, batch)

        cursor, batch ->
          Masks.step(cursor, batch)
      end

      start_supervised!(
        {Masker,
         enabled: true, sweep_every: nil, retry_sweep: 30, step: step, step_backoff: [1, 1, 1]}
      )

      assert {:error, :incomplete} = Masker.sync()
      assert masks(second.id) == []

      Agent.update(failing, fn _ -> false end)
      assert eventually(fn -> Masker.sync() == :ok end)
      assert [%Mask{kind: "joseph"}] = Enum.filter(masks(second.id), &(&1.kind == "joseph"))
    end

    test "keeps one sweep timer, however many live copies are given up on", %{
      session: session
    } do
      {:ok, sweeps} = Agent.start_link(fn -> 0 end)

      step = fn cursor, batch ->
        result = Masks.step(cursor, batch)
        if result == :done, do: Agent.update(sweeps, &(&1 + 1))
        result
      end

      start_supervised!(
        {Masker,
         enabled: true,
         sweep_every: 100,
         retry_sweep: 10,
         step: step,
         write: fn _events -> raise "busy" end,
         retry_backoff: []}
      )

      :ok = Masker.sync()
      for n <- 1..8, do: say(session, "message #{n}")
      Process.sleep(100)

      # One chain of sweeps, every 100 ms: each copy given up on asks for
      # the next sweep sooner, and none adds a chain of its own (which
      # made it about 45 sweeps in this time).
      before = Agent.get(sweeps, & &1)
      Process.sleep(600)
      assert Agent.get(sweeps, & &1) - before <= 12
    end

    test "a live copy withheld for a timeout is tried again, up to a limit", %{
      session: session
    } do
      start_supervised!(
        {Masker,
         enabled: true,
         sweep_every: nil,
         retry_sweep: nil,
         write: &Masks.write(&1, timeout: 0),
         retry_backoff: [5, 5, 5, 5, 5]}
      )

      :ok = Masker.sync()
      event = say(session, slow_text())
      copy = fn -> Repo.get_by(Mask, session_id: session.id, seq: event.seq) end

      # The first try and five more, live.
      assert eventually(fn -> copy.() && copy.().withheld == "timeout:6" end)
      assert copy.().payload["message"] =~ "[withheld:"

      # Two sweeps try again, and then it stays withheld under this version.
      assert Masks.sweep(timeout: 0) == 1
      assert copy.().withheld == "timeout:7"
      assert Masks.sweep(timeout: 0) == 1
      assert copy.().withheld == "timeout:#{Masks.max_tries()}"
      assert Masks.sweep(timeout: 0) == 0
      assert Masks.sweep() == 0
    end

    test "a copy that fails by turns for a timeout and an error stops at the same limit", %{
      session: session
    } do
      event = say(session, slow_text())
      copy = fn -> Repo.get_by(Mask, session_id: session.id, seq: event.seq) end
      fail_as = fn withheld -> Repo.update_all(Mask, set: [withheld: withheld]) end

      assert %{retry: [_]} = Masks.write([event], timeout: 0)
      assert copy.().withheld == "timeout"

      # An error after a timeout counts on from it, and so does a timeout
      # after an error, where each used to start the count again at one.
      fail_as.("error:2")
      Masks.write([event], timeout: 0)
      assert copy.().withheld == "timeout:3"

      fail_as.("error:#{Masks.max_tries() - 1}")
      assert %{retry: []} = Masks.write([event], timeout: 0)
      assert copy.().withheld == "timeout:#{Masks.max_tries()}"
      assert Masks.sweep(timeout: 0) == 0
    end

    test "a worker's event whose session could not be read is not left unwritten" do
      {:ok, tries} = Agent.start_link(fn -> 0 end)

      session_kind = fn id ->
        if Agent.get_and_update(tries, &{&1, &1 + 1}) == 0,
          do: raise("busy"),
          else: Repo.get!(Joseph.Sessions.Session, id).kind
      end

      start_supervised!(
        {Masker,
         enabled: true,
         sweep_every: nil,
         retry_sweep: nil,
         session_kind: session_kind,
         retry_backoff: [5]}
      )

      :ok = Masker.sync()
      worker = running_session()
      {:ok, _} = Sessions.send_input(worker.id, %{body: "hello", sender: "user"})

      assert eventually(fn -> Agent.get(tries, & &1) >= 2 end)
      assert :ok = Masker.sync()
    end

    test "a step passes a conversation with nothing to mask as a step of its own", %{
      session: first
    } do
      say(first, "first conversation")
      second = reset()
      say(second, "second conversation")
      third = reset()
      Masks.sweep()

      # The newest has no events left to mask: the step ends there, so
      # that a failure in the next is a failure at the next.
      cursor = %{sessions: [third.id, second.id, first.id], below: nil}
      assert {:more, %{sessions: [next | _]}, 0, 0} = Masks.step(cursor, 200)
      assert next == second.id
    end
  end

  # Polls `fun` until it gives something truthy, for up to a second.
  defp eventually(fun, tries \\ 100) do
    case fun.() do
      result when result in [nil, false] and tries > 0 ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      result ->
        result
    end
  end

  describe "the masker" do
    test "masks what was there at start, then each event as it is written", %{session: session} do
      say(session, "before the masker started, password: hunter2")
      start_supervised!({Masker, enabled: true, sweep_every: nil})
      :ok = Masker.sync()

      assert [%{payload: %{"message" => "before the masker started, password: [redacted]"}}] =
               session.id |> masks() |> Enum.filter(&(&1.kind == "joseph"))

      say(session, "after, token: abc")
      :ok = Masker.sync()

      assert [_, %{payload: %{"message" => "after, token: [redacted]"}}] =
               session.id |> masks() |> Enum.filter(&(&1.kind == "joseph"))
    end

    test "leaves a worker's events alone" do
      start_supervised!({Masker, enabled: true, sweep_every: nil})
      worker = running_session()
      {:ok, _} = Sessions.send_input(worker.id, %{body: "hello", sender: "user"})
      :ok = Masker.sync()
      assert masks(worker.id) == []
    end

    test "does not start where it is switched off" do
      assert Masker.start_link([]) == :ignore
    end
  end
end
