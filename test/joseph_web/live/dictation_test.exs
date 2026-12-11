defmodule JosephWeb.DictationLiveTest do
  # The microphone button in the shared composer, and the token its hook
  # asks for.
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Joseph.DictationHelpers

  alias Joseph.{Coordinator, Tasks}

  setup do
    {:ok, coordinator} = Coordinator.ensure_started()
    %{coordinator: coordinator}
  end

  test "there is no microphone while dictation is not set up", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#message-body")
    refute has_element?(view, "#message-mic")

    render_hook(view, "dictation_token", %{})
    assert_reply view, %{error: "not_enabled"}
  end

  test "the dashboard's box has a microphone the Dictation hook owns", %{
    conn: conn,
    device: device
  } do
    enable_dictation()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#message-box #message-dictation[phx-hook=Dictation][phx-update=ignore][data-box=message-body][data-state=idle]"
           )

    assert has_element?(view, "#message-mic[type=button][aria-pressed=false][aria-label=Dictate]")
    assert has_element?(view, "#message-dictation [data-dictation-status][role=status]")
    assert has_element?(view, "#message-dictation-message[role=alert][hidden][phx-update=ignore]")
    refute has_element?(view, "#message-dictation[data-session]")

    render_hook(view, "dictation_token", %{})
    assert_reply view, %{token: token}

    assert {:ok, id} = Phoenix.Token.verify(JosephWeb.Endpoint, "dictation", token, max_age: 300)
    assert id == device.id
  end

  test "a session page's box has one too, which names the session", %{
    conn: conn,
    coordinator: coordinator
  } do
    enable_dictation()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the login", name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(
             view,
             "#input-box #input-dictation[phx-hook=Dictation][data-box=input-body][data-session='#{task.id}']"
           )

    assert has_element?(view, "#input-mic[aria-label=Dictate]")
  end
end
