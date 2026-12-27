defmodule JosephWeb.ReadAloudLiveTest do
  # The markup for reading replies aloud and for the phone's assistant
  # gesture. What it does is the hooks' work, tested in a browser in
  # assets/test/read_aloud_dom.test.mjs.
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Joseph.DictationHelpers
  import JosephWeb.OverlayHelpers, only: [found?: 3]

  alias Joseph.{Coordinator, Tasks}

  setup do
    {:ok, coordinator} = Coordinator.ensure_started()
    %{coordinator: coordinator}
  end

  test "the conversation's box has a stop button for reading aloud, hidden", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#message-form > #read-aloud[phx-hook=ReadAloud][phx-update=ignore][hidden][data-messages=messages]"
           )

    assert has_element?(view, "#read-aloud-stop[type=button][data-read-aloud-stop]")
  end

  test "the gesture dictates into the conversation's box, with a countdown before sending", %{
    conn: conn
  } do
    enable_dictation()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#message-dictation[data-assist=message-assist]")
    # It stands in the stack at the end of the conversation, as the
    # "Working" line does, drawn but hidden until there is a countdown.
    assert has_element?(
             view,
             "#conversation-bottom > #message-assist[data-underlay-float=wide][phx-update=ignore]"
           )

    assert has_element?(view, ~s(#message-assist[data-shown="false"][inert]))
    refute has_element?(view, "#message-form #message-assist")
    assert has_element?(view, "#message-assist[role=group][aria-labelledby=message-assist-title]")

    assert has_element?(
             view,
             "#message-assist [data-assist-bar][aria-hidden=true]:not([role]) > span"
           )

    assert has_element?(view, "#message-assist-send[type=button][data-assist-send]")
    assert has_element?(view, "#message-assist-cancel[type=button][data-assist-cancel]")
  end

  test "a task's box has neither", %{conn: conn, coordinator: coordinator} do
    enable_dictation()
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Read me", name: "read-me"})
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "#input-dictation")
    refute has_element?(view, "#input-dictation[data-assist]")
    refute has_element?(view, "#input-assist")
    refute has_element?(view, "#read-aloud")
  end

  describe "the settings" do
    test "read aloud is a section the hook fills, with dictation or without", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(
               view,
               "settings",
               "#settings-read-aloud[phx-hook=ReadAloudSetting][phx-update=ignore]"
             )

      assert found?(
               view,
               "settings",
               "input#settings-read-aloud-on[type=checkbox][data-read-aloud-on]"
             )

      assert found?(
               view,
               "settings",
               "#settings-read-aloud-try[type=button][data-read-aloud-try]"
             )

      assert found?(
               view,
               "settings",
               "#settings-read-aloud-state[data-read-aloud-state][role=status]"
             )

      refute found?(view, "settings", "#settings-assistant")
    end

    test "the assistant's section is there, hidden until the app shows it, with dictation", %{
      conn: conn
    } do
      enable_dictation()
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(
               view,
               "settings",
               "#settings-assistant[phx-hook=AssistantSetting][phx-update=ignore][hidden]"
             )

      assert found?(
               view,
               "settings",
               "#settings-assistant-state[data-assistant-state][role=status]"
             )

      assert found?(
               view,
               "settings",
               "#settings-assistant-open[type=button][data-assistant-open]"
             )
    end
  end
end
