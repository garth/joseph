defmodule JosephWeb.FilesControllerTest do
  use JosephWeb.ConnCase

  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Files

  setup do
    session = create_session(%{harness: "claude-code", name: "builder"})
    dir = Files.dir(session.id)
    File.write!(Path.join(dir, "report.html"), "<h1>Done</h1><script>1</script>")
    File.mkdir_p!(Path.join(dir, "shots"))
    File.write!(Path.join(dir, "shots/after.png"), "png")
    on_exit(fn -> Files.remove(session.id) end)
    %{session: session}
  end

  test "serves a file, sandboxed", %{conn: conn, session: session} do
    conn = get(conn, "/files/#{session.id}/report.html")

    assert response(conn, 200) =~ "<h1>Done</h1>"
    assert ["text/html" <> _] = get_resp_header(conn, "content-type")

    assert get_resp_header(conn, "content-security-policy") == [
             "sandbox allow-scripts allow-popups"
           ]

    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    image = get(conn, "/files/#{session.id}/shots/after.png")
    assert response(image, 200) == "png"
    assert ["image/png" <> _] = get_resp_header(image, "content-type")
  end

  test "a file can be asked for as a download", %{conn: conn, session: session} do
    conn = get(conn, "/files/#{session.id}/report.html?download=1")

    assert response(conn, 200)

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="report.html")
           ]
  end

  test "Joseph's message shows a task's picture in place", %{
    conn: conn,
    session: session
  } do
    {:ok, coordinator} = Joseph.Coordinator.ensure_started()
    address = Files.url(session.id, "shots/after.png")
    {:ok, _} = Joseph.Tasks.notify_user(coordinator, "Here it is:\n\n![After](#{address})")

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             ~s(#messages img[src="/files/#{session.id}/shots/after.png"][alt="After"])
           )
  end

  test "what is not a file in the folder is not found", %{conn: conn, session: session} do
    for path <- ["nope.txt", "shots", "..%2f..%2fjoseph_test.db", "shots/../../x"] do
      assert conn |> get("/files/#{session.id}/#{path}") |> response(404)
    end

    assert conn |> get("/files/#{Ecto.UUID.generate()}/report.html") |> response(404)
    assert conn |> get("/files/#{String.upcase(session.id)}/report.html") |> response(404)
  end

  test "a session ID that climbs out of the files area is not found", %{conn: conn} do
    # Sixteen bytes, which Ecto.UUID.cast/1 takes, and which the router
    # decodes from the address.
    outside = Path.join(Path.dirname(Joseph.Paths.get(:files)), "joseph-escape")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "private")
    on_exit(fn -> File.rm_rf!(outside) end)

    conn = get(conn, "/files/..%2Fjoseph-escape/secret.txt")
    assert response(conn, 404) == "There is no such file."
  end

  describe "a device logged out while a file is on its way" do
    # The test's connection, which logs the device out once the first
    # piece of the file has gone.
    defmodule LogsOut do
      defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn

      def chunk(state, body) do
        send(self(), {:sent, IO.iodata_length(body)})
        :ok = Joseph.Auth.revoke_device(Process.get(:logs_out))
        Plug.Adapters.Test.Conn.chunk(state, body)
      end
    end

    test "gets no more of it", %{conn: conn, session: session, device: device} do
      File.write!(Path.join(Files.dir(session.id), "big.bin"), :binary.copy("x", 1024 * 1024))
      Process.put(:logs_out, device.id)
      {_adapter, state} = conn.adapter

      conn =
        %{conn | adapter: {LogsOut, state}}
        |> assign(:current_device, device)

      assert_raise RuntimeError, ~r/logged out while big.bin/, fn ->
        JosephWeb.FilesController.show(conn, %{
          "session_id" => session.id,
          "path" => ["big.bin"]
        })
      end

      assert_received {:sent, 262_144}
      refute_received {:sent, _}

      # Nothing is left behind for the connection's next request.
      Joseph.Auth.live_socket_id(device.id)
      |> JosephWeb.Endpoint.broadcast("disconnect", %{})

      refute_received %Phoenix.Socket.Broadcast{}
    end

    test "gets nothing when it was logged out just before", %{
      conn: conn,
      session: session,
      device: device
    } do
      :ok = Joseph.Auth.revoke_device(device.id)

      assert_raise RuntimeError, ~r/logged out while report.html/, fn ->
        conn
        |> assign(:current_device, device)
        |> JosephWeb.FilesController.show(%{
          "session_id" => session.id,
          "path" => ["report.html"]
        })
      end

      refute_received {:plug_conn, :sent}
    end
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn, session: session} do
    assert redirected_to(get(conn, "/files/#{session.id}/report.html")) == "/login"
  end

  test "the session page lists the files and finds new ones", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert has_element?(
             view,
             ~s(#files a[href$="/files/#{session.id}/report.html"]),
             "report.html"
           )

    assert has_element?(view, "#files a", "shots/after.png")

    File.write!(Path.join(Files.dir(session.id), "new.txt"), "x")
    view |> element("#files-refresh") |> render_click()
    assert has_element?(view, "#files a", "new.txt")
  end

  test "part of a file can be asked for, as a browser does with a video", %{
    conn: conn,
    session: session
  } do
    File.write!(Path.join(Files.dir(session.id), "clip.mp4"), "0123456789")

    get_range = fn range ->
      conn |> put_req_header("range", range) |> get("/files/#{session.id}/clip.mp4")
    end

    whole = get(conn, "/files/#{session.id}/clip.mp4")
    assert response(whole, 200) == "0123456789"
    assert get_resp_header(whole, "accept-ranges") == ["bytes"]

    assert get_resp_header(whole, "content-length") == ["10"]

    part = get_range.("bytes=2-5")
    assert response(part, 206) == "2345"
    assert get_resp_header(part, "content-range") == ["bytes 2-5/10"]
    assert get_resp_header(part, "content-length") == ["4"]

    assert response(get_range.("bytes=7-"), 206) == "789"
    assert response(get_range.("bytes=-3"), 206) == "789"
    assert response(get_range.("bytes=4-999"), 206) == "456789"

    beyond = get_range.("bytes=10-")
    assert response(beyond, 416)
    assert get_resp_header(beyond, "content-range") == ["bytes */10"]

    assert response(get_range.("bytes=0-1,4-5"), 200) == "0123456789"
    assert response(get_range.("lines=1-2"), 200) == "0123456789"
  end

  test "the files can be deleted from the session page", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    view |> element("#files-delete") |> render_click()

    assert has_element?(view, "#files-empty")
    refute has_element?(view, "#files-delete")
    assert Files.list(session.id) == []
  end

  test "addresses in the log are links", %{conn: conn, session: session} do
    address = Files.url(session.id, "report.html")

    {:ok, _} =
      Joseph.Sessions.append_event(session.id, %{
        type: "progress",
        sender: "session/" <> session.id,
        payload: %{message: "See #{address}. <b>Done</b>"}
      })

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert has_element?(view, ~s(#events a[href="#{address}"][target="_blank"]))
    refute has_element?(view, "#events b")
  end

  test "an empty file and a large one are served whole", %{conn: conn, session: session} do
    dir = Files.dir(session.id)
    File.write!(Path.join(dir, "empty.txt"), "")
    big = :crypto.strong_rand_bytes(600 * 1024)
    File.write!(Path.join(dir, "big.bin"), big)

    assert response(get(conn, "/files/#{session.id}/empty.txt"), 200) == ""
    assert response(get(conn, "/files/#{session.id}/big.bin"), 200) == big

    part =
      conn |> put_req_header("range", "bytes=1000-299999") |> get("/files/#{session.id}/big.bin")

    assert response(part, 206) == binary_part(big, 1000, 299_000)
  end

  test "a session with no files says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{create_session().id}")
    assert has_element?(view, "#files-empty")
  end
end
