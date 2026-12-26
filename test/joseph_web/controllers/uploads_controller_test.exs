defmodule JosephWeb.UploadsControllerTest do
  use JosephWeb.ConnCase

  import Joseph.AttachmentFixtures
  import Joseph.SessionHelpers

  alias Joseph.Attachments

  setup do
    stop_sessions_on_exit()
    clear_uploads_on_exit()
    %{session: create_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp address(attachment), do: Attachments.url_path(attachment.id, attachment.stored_name)

  test "a picture is shown as it is, with the type the server found", %{
    conn: conn,
    session: session
  } do
    attachment = attach(session.id, "Login page.png", png())
    conn = get(conn, address(attachment))

    assert response(conn, 200) == png()
    assert get_resp_header(conn, "content-type") == ["image/png"]
    assert get_resp_header(conn, "content-disposition") == ["inline"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    assert get_resp_header(conn, "cross-origin-resource-policy") == ["same-origin"]
    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]
  end

  test "a picture can be asked for as a download", %{conn: conn, session: session} do
    attachment = attach(session.id, "Login page.png", png())
    conn = get(conn, address(attachment) <> "?download=1")

    assert response(conn, 200) == png()

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="Login_page.png"; filename*=UTF-8''Login%20page.png)
           ]
  end

  test "a page is never opened as one: it is a download of no type", %{
    conn: conn,
    session: session
  } do
    for name <- ["page.html", "page.htm", "page.xhtml", "script.js", "notes.txt", "report.pdf"] do
      attachment = attach(session.id, name, html())
      conn = get(conn, address(attachment))

      assert response(conn, 200) == html()
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"], name
      assert ["attachment; filename=" <> _] = get_resp_header(conn, "content-disposition")
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    end
  end

  test "a page dressed as a picture is a download too", %{conn: conn, session: session} do
    attachment = attach(session.id, "page.png", html())
    conn = get(conn, address(attachment))

    assert response(conn, 200) == html()
    assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
    assert ["attachment; " <> _] = get_resp_header(conn, "content-disposition")
  end

  test "an SVG is a download, which an img element can still show", %{
    conn: conn,
    session: session
  } do
    attachment = attach(session.id, "drawing.svg", svg())
    conn = get(conn, address(attachment))

    assert response(conn, 200) == svg()
    assert get_resp_header(conn, "content-type") == ["image/svg+xml"]

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="drawing.svg"; filename*=UTF-8''drawing.svg)
           ]

    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
  end

  test "the name in a download is the server's, with the first name encoded after it", %{
    conn: conn,
    session: session
  } do
    attachment = attach(session.id, ~s(my "résumé"\r\n.pdf), "%PDF")
    conn = get(conn, address(attachment))

    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~s(filename="my_r_sum.pdf";)
    refute disposition =~ "\n"
    assert disposition =~ "filename*=UTF-8''my%20%22r%C3%A9sum%C3%A9%22.pdf"
  end

  test "a browser that has the file is told it is unchanged", %{conn: conn, session: session} do
    attachment = attach(session.id, "shot.png", png())
    first = get(conn, address(attachment))
    assert [etag] = get_resp_header(first, "etag")

    again = conn |> put_req_header("if-none-match", etag) |> get(address(attachment))
    assert response(again, 304) == ""
  end

  test "what is not an attachment is not found", %{conn: conn, session: session} do
    attachment = attach(session.id, "notes.txt", "hello")
    id = attachment.id

    for path <- [
          "/uploads/#{id}/other.txt",
          "/uploads/#{id}/..%2F#{id}%2Fnotes.txt",
          "/uploads/#{id}/..%2F..%2Fjoseph_test.db",
          "/uploads/#{Ecto.UUID.generate()}/notes.txt",
          "/uploads/..%2F..%2Fetc/passwd",
          "/uploads/not-an-id/notes.txt",
          "/uploads/#{id}/notes.txt%00.png"
        ] do
      assert conn |> get(path) |> response(404), path
    end

    # Longer addresses are not this controller's at all.
    assert conn |> get("/uploads/#{id}/a/notes.txt") |> response(404)
    assert conn |> get("/uploads/#{id}") |> response(404)
  end

  test "a file that has been deleted is not found", %{conn: conn, session: session} do
    attachment = attach(session.id, "notes.txt", "hello")
    File.rm_rf!(Path.dirname(Attachments.path(attachment)))

    assert conn |> get(address(attachment)) |> response(404)
  end

  test "a large file and an empty one go out whole", %{conn: conn, session: session} do
    for content <- [:crypto.strong_rand_bytes(700_000), ""] do
      attachment = attach(session.id, "data.bin", content)
      assert conn |> get(address(attachment)) |> response(200) == content
    end
  end

  # The test's connection, which logs the device out once the first piece
  # of the file has gone.
  defmodule LogsOut do
    defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate send_file(state, status, headers, path, at, length), to: Plug.Adapters.Test.Conn

    def chunk(state, body) do
      send(self(), {:sent, IO.iodata_length(body)})
      :ok = Joseph.Auth.revoke_device(Process.get(:logs_out))
      Plug.Adapters.Test.Conn.chunk(state, body)
    end
  end

  test "a device logged out while a file is on its way gets no more of it", %{
    conn: conn,
    session: session,
    device: device
  } do
    attachment = attach(session.id, "big.bin", :binary.copy("x", 1024 * 1024))
    Process.put(:logs_out, device.id)
    {_adapter, state} = conn.adapter

    assert_raise RuntimeError, ~r/logged out while big.bin/, fn ->
      %{conn | adapter: {LogsOut, state}}
      |> assign(:current_device, device)
      |> JosephWeb.UploadsController.show(%{
        "id" => attachment.id,
        "name" => attachment.stored_name
      })
    end

    assert_received {:sent, 262_144}
    refute_received {:sent, _}
  end

  test "a proxy is asked to pass a file on as it comes", %{conn: conn, session: session} do
    for content <- ["some data", ""] do
      conn = get(conn, address(attach(session.id, "data.bin", content)))
      assert get_resp_header(conn, "x-accel-buffering") == ["no"]
    end
  end

  # The test's connection, which has no way to send a body in pieces.
  defmodule SendsNothing do
    def send_resp(state, status, headers, body) do
      send(self(), {:whole, IO.iodata_to_binary(body)})
      Plug.Adapters.Test.Conn.send_resp(state, status, headers, body)
    end

    def send_chunked(_state, _status, _headers), do: raise("the file was read")
  end

  test "a HEAD request gets the length and reads nothing", %{
    conn: conn,
    session: session,
    device: device
  } do
    attachment = attach(session.id, "data.bin", "some data")
    conn = head(conn, address(attachment))
    assert conn.status == 200
    assert get_resp_header(conn, "content-length") == ["9"]

    test = build_conn()
    {_adapter, state} = test.adapter

    conn =
      %{test | adapter: {SendsNothing, state}}
      |> assign(:current_device, device)
      |> put_private(:joseph_head, true)
      |> JosephWeb.SendFile.send_part(200, "data.bin", 0, 9, fn _, _ -> raise "read" end)

    assert_received {:whole, ""}
    assert get_resp_header(conn, "content-length") == ["9"]
    assert get_resp_header(conn, "x-accel-buffering") == ["no"]
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn, session: session} do
    attachment = attach(session.id, "shot.png", png())

    conn = get(conn, address(attachment))
    assert redirected_to(conn) == "/login"
    refute conn.resp_body =~ "PNG"

    assert redirected_to(get(conn, address(attachment) <> "?download=1")) == "/login"
  end

  test "a browser that has been logged out is refused", %{
    conn: conn,
    session: session,
    device: device
  } do
    attachment = attach(session.id, "shot.png", png())
    assert conn |> get(address(attachment)) |> response(200)

    Joseph.Auth.revoke_device(device.id)
    assert redirected_to(get(conn, address(attachment))) == "/login"
  end
end
