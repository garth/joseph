defmodule Joseph.Push.NotifierAppsTest do
  @moduledoc """
  The notifier with nothing put in its place, so that what it sends goes
  to the Android apps' outbox (`Joseph.Phone.Outbox`) as it does in the
  running server.
  """

  use JosephWeb.ConnCase

  import Ecto.Query
  import Joseph.PhoneHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Phone
  alias Joseph.Phone.{Key, Notice, Outbox}
  alias Joseph.Push.Notifier
  alias Joseph.Repo
  alias Joseph.Sessions

  setup do
    # The browsers' part of a notification runs under this.
    start_supervised!({Task.Supervisor, name: Joseph.Push.TaskSupervisor})
    start_supervised!({Notifier, name: :notifier_with_apps})

    phone = device("Joseph app on Android")
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(phone, public)
    %{phone: phone}
  end

  # Waits until the notifier has dealt with everything sent to it so far.
  defp settled, do: :sys.get_state(:notifier_with_apps)

  defp session(name \\ "builder") do
    {:ok, session} = Sessions.create_session(%{kind: "worker", name: name})
    session
  end

  defp ask(session) do
    {:ok, event} =
      Sessions.append_event(session.id, %{
        type: "permission_requested",
        payload: %{"tool_name" => "Bash", "input" => %{}}
      })

    event
  end

  defp decide(session, request) do
    {:ok, _} =
      Sessions.append_event(session.id, %{
        type: "permission_answered",
        payload: %{"request" => request.seq, "decision" => "allow"}
      })
  end

  defp say(session, text) do
    {:ok, event} =
      Sessions.append_event(session.id, %{type: "user_notified", payload: %{"message" => text}})

    event
  end

  defp key(device), do: Repo.get_by!(Key, device_id: device.id)

  defp rows(device),
    do: Repo.all(from n in Notice, where: n.device_id == ^device.id, order_by: n.id)

  defp used(view), do: render_hook(view, "activity", %{visible: true, idle_ms: 0})
  defp hidden(view), do: render_hook(view, "activity", %{visible: false, idle_ms: nil})

  test "a message and a request go to the app's outbox with the user away", %{phone: phone} do
    session = session()
    said = say(session, "The build is done.")
    asked = ask(session)
    settled()

    assert [
             %{type: "notify", category: "message", title: "Joseph", body: "The build is done."} =
               message,
             %{type: "notify", category: "permission", title: "builder needs your decision"} =
               request
           ] = Outbox.pending(phone.id)

    assert message.tag == "message-#{session.id}-#{said.seq}"
    assert message.url == "/"
    assert request.tag == "permission-#{session.id}-#{asked.seq}"
    assert request.url == "/sessions/#{session.id}"
  end

  test "a request decided at once is never left on the phone", %{phone: phone} do
    session = session()

    # Decided before the app's connection has taken it: it never leaves.
    asked = ask(session)
    decide(session, asked)
    settled()
    assert rows(phone) == []

    # Decided after: the app is told to clear it. The notification is in
    # the outbox before the withdrawal looks for it, however quickly the
    # one follows the other.
    for _ <- 1..20 do
      asked = ask(session)
      settled()
      [%{id: id, tag: tag}] = Outbox.take(key(phone), [])
      decide(session, asked)
      settled()

      assert [%{type: "dismiss", tag: ^tag, id: dismissal}] = Outbox.take(key(phone), [])
      Outbox.acked(phone.id, id)
      Outbox.acked(phone.id, dismissal)
      assert rows(phone) == []
    end
  end

  test "a secret in what Joseph says is masked before it is kept for the app", %{phone: phone} do
    session = session()

    say(
      session,
      "Done. The new password: hunter2-Xq9 is set, and GH_TOKEN=ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u."
    )

    settled()

    assert [%Notice{payload: payload}] = rows(phone)
    stored = inspect(payload)
    assert stored =~ "[redacted]"
    refute stored =~ "hunter2"
    refute stored =~ "ghp_"

    # And so is what goes on the connection.
    assert [%{body: body}] = Outbox.take(key(phone), [])
    assert body =~ "Done. The new password: [redacted]"
    refute body =~ "hunter2"
    refute body =~ "ghp_"
  end

  test "a permission request is kept for the app in the server's words, with nothing of the request",
       %{phone: phone} do
    session = session()
    token = "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"

    requests = [
      # A field's name that is the secret, as a map and as JSON.
      {"mcp__db__connect", %{"hunter2" => "x"}},
      {"mcp__db__connect", Jason.encode!(%{"hunter2" => "x"})},
      # A secret in a value, and an MCP tool whose name holds one.
      {"mcp__db__connect", %{"value" => "Xq9hunter2tR7", "command" => "echo " <> token}},
      {"mcp__db__connect_hunter2", %{}},
      # A Copilot title, with and without its screen flag.
      {"connect (hunter2)", %{"message" => "hunter2"}},
      {"Bash", %{"command" => "echo hunter2 | sudo -S reboot"}}
    ]

    for {tool, input} <- requests do
      {:ok, _event} =
        Sessions.append_event(session.id, %{
          type: "permission_requested",
          payload: %{"tool_name" => tool, "tool_input" => input}
        })
    end

    {:ok, _event} =
      Sessions.append_event(session.id, %{
        type: "permission_requested",
        payload: %{
          "tool_name" => "Path permission needed: hunter2",
          "tool_input" => %{"message" => "hunter2"},
          "screen" => true
        }
      })

    settled()

    stored = rows(phone)
    assert length(stored) == 7

    for %Notice{payload: payload} <- stored do
      refute inspect(payload) =~ "hunter2"
      refute inspect(payload) =~ "R7xK2m"
      refute inspect(payload) =~ "connect"
    end

    assert Enum.map(Outbox.take(key(phone), []), & &1.body) == [
             "It wants to use a tool.",
             "It wants to use a tool.",
             "It wants to use a tool.",
             "It wants to use a tool.",
             "It wants to use a tool.",
             "It wants to run a shell command.",
             "It is waiting at a permission prompt."
           ]
  end

  test "a catch-up that is only about requests goes when the last of them is decided", %{
    conn: conn,
    phone: phone
  } do
    session = session()
    {:ok, view, _html} = live(conn, other_page())
    used(view)

    first = ask(session)
    second = ask(session)
    settled()
    assert rows(phone) == []

    # The user goes away: one notification for the two.
    hidden(view)
    settled()

    assert [%{type: "notify", tag: "catch-up", category: "permission", id: id}] =
             Outbox.take(key(phone), [])

    Outbox.acked(phone.id, id)

    # Reading the conversation does not take it back: the requests wait.
    {:ok, dashboard, _html} = live(conn, ~p"/")
    used(dashboard)
    settled()
    assert Outbox.take(key(phone), []) == []

    # Nor does deciding one of the two.
    decide(session, first)
    settled()
    assert Outbox.take(key(phone), []) == []

    decide(session, second)
    settled()
    assert [%{type: "dismiss", tag: "catch-up"}] = Outbox.take(key(phone), [])
  end

  test "a catch-up with a message in it goes when the conversation is read", %{
    conn: conn,
    phone: phone
  } do
    session = session()
    {:ok, view, _html} = live(conn, other_page())
    used(view)

    say(session, "One thing.")
    request = ask(session)
    settled()
    hidden(view)
    settled()

    assert [%{type: "notify", tag: "catch-up", category: "message", id: id}] =
             Outbox.take(key(phone), [])

    Outbox.acked(phone.id, id)

    # Deciding the request does not take it back: the message is unread.
    decide(session, request)
    settled()
    assert Outbox.take(key(phone), []) == []

    {:ok, dashboard, _html} = live(conn, ~p"/")
    used(dashboard)
    settled()
    assert [%{type: "dismiss", category: "message"}] = Outbox.take(key(phone), [])
  end

  test "a new login is queued for the apps on the other devices, and not for the new one's own",
       %{phone: phone, conn: conn} do
    start_supervised!(
      {Notifier, name: :login_notifier, alert_grace: 100, alert_interval: 0, prune_every: nil},
      id: :logins
    )

    Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(phone.id))

    # The new device has an app of its own by the time the notice goes.
    new = device("Another phone")
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(new, public)

    assert_receive {:phone, :outbox}, 2_000
    tag = "login-#{new.id}"

    assert [
             %{
               type: "notify",
               category: "login",
               tag: ^tag,
               title: "New login with a login link",
               body: "At " <> _,
               url: "/?settings=1",
               id: id
             }
           ] = Outbox.take(key(phone), [])

    assert Outbox.take(key(new), []) == []
    Outbox.acked(phone.id, id)

    # Reading the conversation takes back Joseph's messages, and not this.
    {:ok, dashboard, _html} = live(conn, ~p"/")
    used(dashboard)
    :sys.get_state(:login_notifier)
    assert Outbox.take(key(phone), []) == []
    assert [%{kind: "notify", category: "login"}] = rows(phone)
  end

  test "what the outbox has kept long enough is deleted on a timer", %{phone: phone} do
    Outbox.notify(%{title: "Joseph", body: "Old words.", tag: "message-s-1", category: "message"})
    then = DateTime.add(DateTime.utc_now(), -25 * 60 * 60)
    Repo.update_all(from(n in Notice, where: n.device_id == ^phone.id), set: [inserted_at: then])

    start_supervised!({Notifier, name: :pruning_notifier, prune_every: 20}, id: :pruning)
    Process.sleep(80)
    :sys.get_state(:pruning_notifier)
    assert rows(phone) == []
  end
end
