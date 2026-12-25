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

    assert has_element?(view, "#attention", "Not able to take a message")
    assert has_element?(view, "#attention-message", "text in the terminal's input box")
    assert has_element?(view, "#attention-message", "A prompt the agent suggests")
  end
end
