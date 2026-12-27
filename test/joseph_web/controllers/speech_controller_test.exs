defmodule JosephWeb.SpeechControllerTest do
  use JosephWeb.ConnCase, async: false

  import Joseph.SpeechHelpers
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  setup do
    enable_speech()
    speech_answers()
  end

  defp ask(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/speech", Jason.encode!(body))
  end

  test "answers the words as sound, for this browser to play and not to keep", %{conn: conn} do
    conn = ask(conn, %{text: "The build passed."})
    assert response(conn, 200) == wav()
    assert get_resp_header(conn, "content-type") == ["audio/wav"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert_received {:spoken, "northern_english_male", "The build passed."}
  end

  @tag :logged_out
  test "a browser that is not logged in gets no speech" do
    conn = ask(build_conn(), %{text: "The build passed."})
    assert redirected_to(conn) == "/login"
    refute_received {:spoken, _, _}
  end

  test "a request without the page's forgery token is refused", %{conn: conn} do
    # Plug.Test's connections skip the check unless told not to.
    conn = put_private(conn, :plug_skip_csrf_protection, false)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      ask(conn, %{text: "The build passed."})
    end

    refute_received {:spoken, _, _}
  end

  test "takes words alone, and not too many", %{conn: conn} do
    for body <- [
          %{},
          %{text: ""},
          %{text: 5},
          %{text: ["a"]},
          %{message: 1},
          %{path: "/etc/passwd"}
        ] do
      assert json_response(ask(conn, body), 400) == %{"error" => "empty"}
    end

    assert json_response(ask(conn, %{text: String.duplicate("a", 1001)}), 413) ==
             %{"error" => "too_long"}

    refute_received {:spoken, _, _}
  end

  test "the page cannot choose the voice or the service's address", %{conn: conn} do
    ask(conn, %{text: "Hello.", voice: "alba", url: "http://elsewhere.test"})
    assert_received {:spoken, "northern_english_male", "Hello."}
  end

  test "over the limits it says it is busy", %{conn: conn} do
    Application.put_env(:joseph, Joseph.Speech.Limiter, requests: 1)
    on_exit(fn -> Application.delete_env(:joseph, Joseph.Speech.Limiter) end)
    assert ask(conn, %{text: "One."}).status == 200
    assert json_response(ask(conn, %{text: "Two."}), 429) == %{"error" => "busy"}
  end

  test "without a voice, or with a service that fails, it says so", %{conn: conn} do
    Req.Test.stub(Joseph.Speech.Engine, &Plug.Conn.send_resp(&1, 500, ""))

    capture_log(fn ->
      assert json_response(ask(conn, %{text: "One."}), 503) == %{"error" => "failed"}
    end)

    enable_speech(url: nil)
    assert json_response(ask(conn, %{text: "One."}), 503) == %{"error" => "off"}
  end

  test "the log has nothing of the words, at any level", %{conn: conn} do
    before = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: before) end)

    log =
      capture_log([level: :debug], fn ->
        assert ask(conn, %{text: "The secret words."}).status == 200
        Req.Test.stub(Joseph.Speech.Engine, &Plug.Conn.send_resp(&1, 500, ""))
        assert ask(conn, %{text: "The secret words."}).status == 503
      end)

    assert log =~ "the speech service answered 500"
    refute log =~ "secret"
  end

  test "a page says whether the server has a voice", %{conn: conn} do
    assert conn |> get("/") |> html_response(200) =~ ~s(<meta name="joseph-speech")
    enable_speech(url: nil)
    refute conn |> get("/") |> html_response(200) =~ "joseph-speech"
  end

  describe "the settings" do
    import JosephWeb.OverlayHelpers

    test "offer the voices when there are two, and keep the choice", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/?settings=1")
      render(view)

      assert found?(
               view,
               "settings",
               "#settings-read-aloud[data-voice='Northern English Male']"
             )

      assert found?(
               view,
               "settings",
               "#settings-voice-name option[selected][value=northern_english_male]"
             )

      push_to(view, "#settings-menu", "voice_save", %{"voice" => %{"name" => "alba"}})
      assert Joseph.Speech.voice() == "alba"
      assert found?(view, "settings", "#settings-voice-name option[selected][value=alba]")
      assert found?(view, "settings", "#settings-read-aloud[data-voice=Alba]")

      push_to(view, "#settings-menu", "voice_save", %{"voice" => %{"name" => "nobody"}})
      assert Joseph.Speech.voice() == "alba"
    end

    test "have no choice of voice with one, or with none", %{conn: conn} do
      for overrides <- [[voices: ["northern_english_male"]], [url: nil]] do
        enable_speech(overrides)
        {:ok, view, _html} = live(conn, ~p"/?settings=1")
        render(view)
        refute found?(view, "settings", "#settings-voice")
        assert found?(view, "settings", "#settings-read-aloud")
      end
    end
  end
end
