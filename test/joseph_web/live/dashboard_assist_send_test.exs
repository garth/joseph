defmodule JosephWeb.DashboardAssistSendTest do
  @moduledoc """
  A send that the page marks as the phone's assistant gesture's goes to
  Joseph only with the app's proof that the phone is unlocked, where the
  device's app can give one (`Joseph.Phone.Unlock`).
  """

  use JosephWeb.ConnCase

  import ExUnit.CaptureLog
  import Joseph.AttachmentFixtures
  import Joseph.PhoneHelpers
  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Phone
  alias Joseph.Phone.Unlock
  alias Joseph.Sessions

  setup %{device: device} do
    stop_sessions_on_exit()
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")

    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public, "0.4.0")
    {unlock, private} = key_pair()

    %{session: session, unlock: unlock, private: private}
  end

  # A send with the mark as the page sets it. The field is drawn empty,
  # and the page fills it, which the test's form will not do for a hidden
  # field, so the event is sent as the form would send it.
  defp send_marked(view, text, mark) do
    render_submit(view, "send", %{"message" => %{"body" => text, "assist" => mark}})
  end

  defp texts(session) do
    for input <- Sessions.list_inputs(session.id), do: input.body
  end

  test "Joseph's message box has the field for the mark, drawn empty", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             ~s|#message-form input#message-assist-mark[type=hidden][data-assist-mark][name="message[assist]"][value=""]|
           )

    # `#message-assist` is the countdown, which the page finds by that id.
    refute has_element?(view, "input#message-assist")
  end

  describe "a device whose app gave an unlock key" do
    setup %{device: device, unlock: unlock} do
      :ok = Phone.set_lock(device.id, unlock, true)
    end

    test "sends the gesture's words with the proof", %{
      conn: conn,
      device: device,
      session: session,
      private: private
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      nonce = Unlock.issue(device.id)

      send_marked(
        view,
        "  Send the report\r\nto Dana  ",
        unlock_proof(private, nonce, "Send the report\nto Dana")
      )

      assert "Send the report\nto Dana" in texts(session)
      assert_push_event view, "composer:clear", %{}
    end

    test "sends nothing without one, keeps the box, and logs no words", %{
      conn: conn,
      session: session
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      log =
        capture_log(fn ->
          html = send_marked(view, "The secret words", "1")
          assert html =~ "did not show that it was unlocked"
        end)

      refute "The secret words" in texts(session)
      refute_push_event view, "composer:clear", %{}, 50
      assert log =~ "was refused (missing)"
      refute log =~ "secret"
    end

    test "sends nothing while a file is attached, which the proof does not cover", %{
      conn: conn,
      device: device,
      session: session,
      private: private
    } do
      clear_uploads_on_exit()
      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> file_input("#attach-form", :attachments, [
        %{name: "notes.txt", content: "Notes", type: "text/plain"}
      ])
      |> render_upload("notes.txt")

      nonce = Unlock.issue(device.id)
      html = send_marked(view, "With a file", unlock_proof(private, nonce, "With a file"))
      assert html =~ "files are attached"
      refute Enum.any?(texts(session), &(&1 =~ "With a file"))
    end

    test "says a proof came too late when it did, as after a restart of the server", %{
      conn: conn,
      device: device,
      session: session,
      private: private
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      nonce = Unlock.issue(device.id)
      # The next nonce takes its place, as a restart would clear it.
      Unlock.issue(device.id)

      html = send_marked(view, "Late words", unlock_proof(private, nonce, "Late words"))
      assert html =~ "that took too long"
      refute html =~ "did not show that it was unlocked"
      refute "Late words" in texts(session)
    end

    test "sends nothing with a proof for other words, a used one or rubbish", %{
      conn: conn,
      device: device,
      session: session,
      private: private
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      log =
        capture_log(fn ->
          nonce = Unlock.issue(device.id)
          send_marked(view, "Delete everything", unlock_proof(private, nonce, "Send it"))

          nonce = Unlock.issue(device.id)
          proof = unlock_proof(private, nonce, "Send it")
          send_marked(view, "Send it", proof)
          send_marked(view, "Send it", proof)

          for mark <- ["{", "[]", "null", "0", ~s|{"nonce":1}|, "true"] do
            send_marked(view, "Rubbish mark", mark)
          end
        end)

      assert Enum.count(texts(session), &(&1 == "Send it")) == 1
      refute "Delete everything" in texts(session)
      refute "Rubbish mark" in texts(session)
      assert log =~ "was refused (signature)"
      assert log =~ "was refused (stale)"
      refute log =~ "Delete everything"
    end

    test "a proof made for another device's nonce sends nothing", %{
      conn: conn,
      session: session,
      private: private
    } do
      other = device("Another phone")
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(other, public)
      {other_unlock, _other_private} = key_pair()
      :ok = Phone.set_lock(other.id, other_unlock, true)
      theirs = Unlock.issue(other.id)

      {:ok, view, _html} = live(conn, ~p"/")

      capture_log(fn ->
        send_marked(view, "Send it", unlock_proof(private, theirs, "Send it"))
      end)

      refute "Send it" in texts(session)
    end

    test "what the user sends themselves needs no proof", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")

      view |> form("#message-form", message: %{body: "Typed by hand"}) |> render_submit()
      send_marked(view, "With an empty mark", "")

      assert "Typed by hand" in texts(session)
      assert "With an empty mark" in texts(session)
    end
  end

  describe "a device whose app gave no version and has not said how the lock stands" do
    test "sends nothing with the bare mark", %{conn: conn, device: device, session: session} do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      {:ok, view, _html} = live(conn, ~p"/")

      capture_log(fn -> send_marked(view, "With the bare mark", "1") end)

      refute "With the bare mark" in texts(session)
    end
  end

  describe "a device whose app gave no unlock key" do
    test "sends the gesture's words as before", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")

      send_marked(view, "From an older phone", "1")

      assert "From an older phone" in texts(session)
    end
  end
end
