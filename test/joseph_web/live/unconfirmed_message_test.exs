defmodule JosephWeb.UnconfirmedMessageTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.Server
  alias Joseph.Tasks

  setup do
    Fake.observe()
    Application.put_env(:joseph, :unconfirmed_grace, 0)
    on_exit(fn -> Application.delete_env(:joseph, :unconfirmed_grace) end)

    {:ok, coordinator} = Coordinator.ensure_started()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the login", name: "fix-login"})
    Fake.mid_turn(true)
    Fake.unsure(true)
    %{coordinator: coordinator, task: task}
  end

  defp in_doubt(session, body) do
    {:ok, %{state: "unconfirmed"}} =
      Sessions.send_input(session.id, %{body: body, sender: "user"})

    pid = GenServer.whereis(Server.via(session.id))
    send(pid, :check_agent)
    :sys.get_state(pid)
  end

  defp state(session, body),
    do: Enum.find(Sessions.list_inputs(session.id), &(&1.body == body)).state

  test "a task's page asks about it, with what each choice can lead to",
       %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    refute has_element?(view, "#unconfirmed-#{task.id}")

    in_doubt(task, "Use <main>")

    # Read out as it appears, and where the focus goes from its buttons.
    assert has_element?(view, "#message-status[role=status][tabindex='-1']", "Choose whether")
    assert has_element?(view, "#drop-#{task.id}[phx-click*='#message-status']")
    assert has_element?(view, "#unconfirmed-#{task.id}", "clear that box first")
    assert has_element?(view, "#unconfirmed-#{task.id}", "may not have arrived")
    assert has_element?(view, "#unconfirmed-#{task.id}", "still be in the terminal's input box")
    assert has_element?(view, "#unconfirmed-#{task.id}", "could repeat it")
    assert has_element?(view, "#unconfirmed-#{task.id}-body", "Use <main>")
    # The notice says it all, so the general one is not there as well.
    refute has_element?(view, "#attention")
  end

  test "Send again sends it once more, and Drop gives it up", %{conn: conn, task: task} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    in_doubt(task, "Use main")

    # In doubt a second time, it is asked about again.
    view |> element("#send-again-#{task.id}") |> render_click()
    assert state(task, "Use main") == "unconfirmed"
    send(GenServer.whereis(Server.via(task.id)), :check_agent)
    :sys.get_state(GenServer.whereis(Server.via(task.id)))
    assert has_element?(view, "#drop-#{task.id}")

    Fake.unsure(false)
    view |> element("#send-again-#{task.id}") |> render_click()
    assert state(task, "Use main") == "sent"
    refute has_element?(view, "#unconfirmed-#{task.id}")

    Fake.unsure(true)
    in_doubt(task, "Use dev")
    view |> element("#drop-#{task.id}") |> render_click()
    assert state(task, "Use dev") == "dropped"
    refute has_element?(view, "#unconfirmed-#{task.id}")
    assert has_element?(view, "#events", "Message dropped, though it may have arrived")
  end

  test "a page that is behind settles nothing", %{conn: conn, task: task} do
    in_doubt(task, "Use main")
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    {_input, hold} = Sessions.unconfirmed_input(task.id)

    html =
      render_click(view, "resolve_message", %{
        "session" => task.id,
        "hold" => hold + 1,
        "action" => "drop"
      })

    assert html =~ "already been settled"
    assert state(task, "Use main") == "unconfirmed"
  end

  test "Joseph's own message is asked about above the conversation",
       %{conn: conn, coordinator: coordinator} do
    {:ok, _} = Sessions.set_status(coordinator.id, "starting")
    {:ok, _} = Sessions.set_status(coordinator.id, "running")
    {:ok, view, _html} = live(conn, ~p"/")
    in_doubt(coordinator, "What is new?")

    assert has_element?(view, "#permissions #unconfirmed-#{coordinator.id}", "What is new?")
    assert has_element?(view, "#unconfirmed-#{coordinator.id}-terminal")

    view |> element("#drop-#{coordinator.id}") |> render_click()
    assert state(coordinator, "What is new?") == "dropped"
    refute has_element?(view, "#permissions")
  end

  test "Joseph's own message that waits shows on an open page, with why, until it goes in",
       %{conn: conn, coordinator: coordinator} do
    Application.put_env(:joseph, :waiting_after, 0)
    on_exit(fn -> Application.put_env(:joseph, :waiting_after, nil) end)
    Fake.unsure(false)
    Fake.hold_send(:dialog)
    {:ok, _} = Sessions.set_status(coordinator.id, "starting")
    {:ok, _} = Sessions.set_status(coordinator.id, "running")
    {:ok, _} = Sessions.set_status(coordinator.id, "idle")
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#permissions")

    {:ok, %{state: "queued"}} =
      Sessions.send_input(coordinator.id, %{body: "What is new?", sender: "user"})

    pid = GenServer.whereis(Server.via(coordinator.id))
    send(pid, :check_agent)
    :sys.get_state(pid)

    assert has_element?(view, "#permissions #waiting-#{coordinator.id}", "shows a prompt")
    assert has_element?(view, "#waiting-#{coordinator.id}-terminal")
    assert has_element?(view, "#message-status", "not been able to take a message")

    Fake.hold_send(nil)
    send(pid, :check_agent)
    :sys.get_state(pid)
    refute has_element?(view, "#permissions")
  end

  test "a message that has waited a long time has its reason on the page",
       %{conn: conn, task: task} do
    Application.put_env(:joseph, :waiting_after, 0)
    on_exit(fn -> Application.put_env(:joseph, :waiting_after, nil) end)
    :ok = Sessions.signal(task.id, "turn_ended")
    Fake.hold_send(:draft)

    {:ok, %{state: "queued"}} = Sessions.send_input(task.id, %{body: "Next", sender: "user"})
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    pid = GenServer.whereis(Server.via(task.id))
    send(pid, :check_agent)
    :sys.get_state(pid)

    card = "#waiting-#{task.id}"
    assert has_element?(view, card, "The task has not been able to take a message")
    assert has_element?(view, card <> "-body", "Next")
    assert has_element?(view, "#message-status", "The task has not been able to take a message")
    refute has_element?(view, "#attention")

    # To press Enter there would have the message go in twice.
    reason = view |> element(card <> "-reason") |> render()
    assert reason =~ "Clear the box"
    assert reason =~ "types the message in once"
    assert reason =~ "A prompt the agent suggests"
    refute reason =~ "press Enter"
  end

  defp waits(%{task: task}) do
    Fake.unsure(false)
    Fake.hold_send(:draft)
    Application.put_env(:joseph, :waiting_after, 0)
    on_exit(fn -> Application.put_env(:joseph, :waiting_after, nil) end)
    :ok = Sessions.signal(task.id, "turn_ended")
    {:ok, _} = Sessions.send_input(task.id, %{body: "Next", sender: "user"})
    {:ok, _} = Sessions.send_input(task.id, %{body: "And then", sender: "user"})
    check(task)
  end

  defp check(task) do
    pid = GenServer.whereis(Server.via(task.id))
    send(pid, :check_agent)
    :sys.get_state(pid)
  end

  describe "a message that waits" do
    setup :waits

    test "can be dropped on the task's page, and the next one goes on",
         %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(view, "#drop-waiting-#{task.id}[phx-click*='#message-status']")

      Fake.hold_send(nil)
      html = view |> element("#drop-waiting-#{task.id}") |> render_click()
      assert html =~ "Dropped."
      assert state(task, "Next") == "cancelled"
      assert state(task, "And then") == "delivered"
      refute has_element?(view, "#waiting-#{task.id}")
    end

    test "that has gone in before the choice is not dropped, and the page says so",
         %{conn: conn, task: task} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
      seq = Enum.find(Sessions.list_inputs(task.id), &(&1.body == "Next")).seq
      Fake.hold_send(nil)
      check(task)

      html = render_click(view, "drop_waiting", %{"session" => task.id, "input" => seq})
      assert html =~ "Too late to drop"
      assert state(task, "Next") == "delivered"
    end

    test "that a launch took with it is not dropped", %{task: task} do
      seq = Enum.find(Sessions.list_inputs(task.id), &(&1.body == "Next")).seq
      Fake.launched({:ran, %{native_session_id: "native-" <> task.id, input_seq: seq}})

      assert Sessions.drop_waiting(task.id, seq) == {:error, :settled}
      assert state(task, "Next") == "delivered"
    end

    test "is not dropped when the choice comes while it is typed in", %{task: task} do
      seq = Enum.find(Sessions.list_inputs(task.id), &(&1.body == "Next")).seq
      Fake.hold_send(nil)
      Fake.slow_send(300)
      send(GenServer.whereis(Server.via(task.id)), :check_agent)

      assert Sessions.drop_waiting(task.id, seq) == {:error, :settled}
      assert state(task, "Next") == "delivered"
      assert_received {:harness, :send, _id, "Next"}
    end
  end

  # A terminal that gives no answer is trouble also during a turn. Once it
  # answers with a dialog, the message only waits for the turn to end.
  test "an open page loses the card when a wait is no trouble any more",
       %{conn: conn, task: task} do
    Application.put_env(:joseph, :waiting_after, 0)
    on_exit(fn -> Application.put_env(:joseph, :waiting_after, nil) end)
    Fake.unsure(false)
    Fake.times_out([:interject])
    {:ok, _} = Sessions.send_input(task.id, %{body: "Next", sender: "user"})
    check(task)
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert has_element?(view, "#waiting-#{task.id}", "The terminal gives no answer")

    Fake.times_out([])
    Fake.hold(:dialog)
    check(task)
    refute has_element?(view, "#waiting-#{task.id}")
    assert has_element?(view, "#events", "No longer waiting")
    assert state(task, "Next") == "queued"
  end

  test "an open page loses the label when the message is settled elsewhere",
       %{conn: conn, task: task} do
    in_doubt(task, "Use main")
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")
    assert render(view) =~ "did a message arrive?"

    {_input, hold} = Sessions.unconfirmed_input(task.id)
    {:ok, _} = Sessions.resolve_input(task.id, hold, "drop")
    refute render(view) =~ "did a message arrive?"
  end

  test "Joseph's own message that waits can be dropped above the conversation",
       %{conn: conn, coordinator: coordinator} do
    waits(%{task: running(coordinator)})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#permissions #waiting-#{coordinator.id}-body", "Next")
    Fake.hold_send(nil)
    view |> element("#drop-waiting-#{coordinator.id}") |> render_click()
    assert state(coordinator, "Next") == "cancelled"
    refute has_element?(view, "#waiting-#{coordinator.id}")
  end

  defp running(coordinator) do
    {:ok, _} = Sessions.set_status(coordinator.id, "starting")
    {:ok, _} = Sessions.set_status(coordinator.id, "running")
    coordinator
  end
end
