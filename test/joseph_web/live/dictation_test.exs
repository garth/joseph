defmodule JosephWeb.DictationLiveTest do
  # The microphone button in the shared composer, and the token its hook
  # asks for.
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Joseph.DictationHelpers
  import JosephWeb.OverlayHelpers, only: [found?: 3]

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
             "#message-box #message-dictation[phx-hook=Dictation][phx-update=ignore][data-box=message-body]"
           )

    assert has_element?(view, "#message-mic[type=button][data-state=idle][aria-label=Dictate]")
    assert has_element?(view, "#message-dictation [data-dictation-status][role=status]")
    assert has_element?(view, "#message-dictation-message[role=alert][hidden][phx-update=ignore]")

    # The row for live text, which the hook fills and the box never holds.
    assert has_element?(view, "#message-dictation[data-live=message-dictation-live]")

    assert has_element?(
             view,
             "#message-dictation-live[hidden][aria-hidden=true][phx-update=ignore] [data-live-stable]"
           )

    refute has_element?(view, "#message-dictation[data-session]")

    # The panel a phone shows while it records, which the hook fills.
    assert has_element?(view, "#message-dictation[data-panel=message-dictation-panel]")

    assert has_element?(
             view,
             "#message-form > #message-dictation-panel[hidden][phx-update=ignore]"
           )

    assert has_element?(
             view,
             "#message-dictation-panel button[type=button][data-dictation-panel-stop]"
           )

    assert has_element?(view, "#message-dictation-panel [data-dictation-hint]")
    assert has_element?(view, "#message-dictation-panel [data-dictation-panel-time]")

    render_hook(view, "dictation_token", %{})
    assert_reply view, %{token: token}

    assert {:ok, id} = Phoenix.Token.verify(JosephWeb.Endpoint, "dictation", token, max_age: 300)
    assert id == device.id
  end

  test "the box has a strip for the corrections, and the page passes on what to learn", %{
    conn: conn
  } do
    enable_dictation()
    dir = Joseph.Vault.dir(:dictation)
    File.write!(Path.join(dir, "glossary.md"), "- Glühwein\n")

    on_exit(fn ->
      Enum.each(~w(glossary.md learned.md rejected.md), &File.rm(Path.join(dir, &1)))
    end)

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#message-corrections[phx-update=ignore][hidden][role=group]")
    assert has_element?(view, "#message-dictation[data-corrections=message-corrections]")

    render_hook(view, "dictation_learn", %{
      "kind" => "misheard",
      "heard" => "Blue Queen",
      "meant" => "Glühwein"
    })

    assert_reply view, %{ok: true}
    assert [%{term: "Glühwein", aliases: ["Blue Queen"]}] = Joseph.Dictation.Learned.aliases()

    render_hook(view, "dictation_learn", %{
      "kind" => "undone",
      "heard" => "glue wine",
      "meant" => "Glühwein"
    })

    assert_reply view, %{ok: true}

    render_hook(view, "dictation_learn", %{
      "kind" => "misheard",
      "heard" => "blue cheese",
      "meant" => "Stilton"
    })

    assert_reply view, %{ok: false}
  end

  test "the debug log has the event of a retyped word without the words", %{conn: conn} do
    enable_dictation()
    {:ok, view, _html} = live(conn, ~p"/")
    level = Logger.level()
    Logger.configure(level: :debug)

    log =
      try do
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          render_hook(view, "dictation_learn", %{
            "kind" => "undone",
            "heard" => "glue wine",
            "meant" => "Glühwein"
          })

          assert_reply view, %{ok: _}
        end)
      after
        Logger.configure(level: level)
      end

    # LiveView's line for the event, with the parameter that is no word.
    assert log =~ "dictation_learn"
    assert log =~ ~s("kind" => "undone")
    refute log =~ "glue wine"
    refute log =~ "Glühwein"

    # The filters from before are still there, and hide nothing else.
    assert Phoenix.Logger.filter_values(%{
             "password" => "a",
             "token" => "b",
             "code" => "c",
             "kind" => "misheard",
             "body" => "d"
           }) == %{
             "password" => "[FILTERED]",
             "token" => "[FILTERED]",
             "code" => "[FILTERED]",
             "kind" => "misheard",
             "body" => "d"
           }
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
    assert has_element?(view, "#input-form > #input-dictation-panel[hidden]")
  end

  describe "keeping the screen on, in the settings" do
    test "says what else keeps the screen on, with dictation only where it is set up", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(view, "settings", "#screen")

      assert JosephWeb.OverlayHelpers.text(view, "settings", "#keep-screen-on-note") =~
               "Either way, the screen stays on while a reply is read aloud."

      enable_dictation()
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(view, "settings", "#screen p#keep-screen-on-note[data-keep-on-note]")

      assert JosephWeb.OverlayHelpers.text(view, "settings", "#keep-screen-on-note") =~
               "Either way, the screen stays on while you dictate and while a reply is read aloud."
    end
  end

  describe "push-to-talk in the settings" do
    # The key is kept in the browser, so the PushToTalkSetting hook fills
    # the section (assets/js/ptt.js, tested in assets/test/ptt.test.mjs).
    test "the section is there while dictation is set up", %{conn: conn} do
      enable_dictation()
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(
               view,
               "settings",
               "#push-to-talk[phx-hook=PushToTalkSetting][phx-update=ignore]"
             )

      assert found?(view, "settings", "#push-to-talk select#push-to-talk-key[data-ptt-key]")
      assert found?(view, "settings", "#push-to-talk-other[type=button][data-ptt-other]")
      assert found?(view, "settings", "#push-to-talk-state[data-ptt-state][role=status]")
    end

    test "and not otherwise", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(view, "settings", "#settings-panel")
      refute found?(view, "settings", "#push-to-talk")
    end
  end
end
