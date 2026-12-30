defmodule JosephWeb.SlowSendTest do
  # A message from the box to a session that does not answer in time. The
  # page keeps the message, and sending it again delivers it once.
  use JosephWeb.ConnCase

  import Ecto.Query, only: [where: 2]
  import Joseph.AttachmentFixtures
  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Attachments
  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks

  @key String.duplicate("a1", 16)
  @other String.duplicate("b2", 16)

  setup do
    stop_sessions_on_exit()
    clear_uploads_on_exit()
    Joseph.Harness.Fake.observe()

    before = Application.get_env(:joseph, Sessions, [])
    on_exit(fn -> Application.put_env(:joseph, Sessions, before) end)

    {:ok, joseph} = Coordinator.ensure_started()
    :ok = Sessions.signal(joseph.id, "ready")

    task = create_session(%{harness: "claude-code", name: "builder"})
    {:ok, _} = Sessions.send_input(task.id, %{body: "Build it", sender: "user"})
    {:ok, task} = Sessions.start(task.id)
    :ok = Sessions.signal(task.id, "turn_ended")

    %{joseph: joseph, task: task}
  end

  # Runs `fun` while the session's process answers nobody.
  defp while_slow(session, fun) do
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    :sys.get_state(pid)
    before = Application.get_env(:joseph, Sessions, [])
    Application.put_env(:joseph, Sessions, Keyword.put(before, :call_timeout, 100))
    :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
      :sys.get_state(pid)
      Application.put_env(:joseph, Sessions, before)
    end
  end

  defp submit(view, form, body, key),
    do: view |> element(form) |> render_submit(%{message: %{body: body, key: key}})

  defp sent(session, text) do
    for event <- Sessions.list_events(session.id),
        event.type == "input_queued",
        (event.payload["text"] || event.payload["body"]) =~ text,
        do: event
  end

  defp upload(view, name) do
    view
    |> file_input("#attach-form", :attachments, [
      %{name: name, content: png(), type: "image/png"}
    ])
    |> render_upload(name)
  end

  for {page, form} <- [joseph: "#message-form", task: "#input-form"] do
    describe "the box on #{page}'s page" do
      setup %{conn: conn} = context do
        session = context[unquote(page)]
        path = if unquote(page) == :joseph, do: ~p"/", else: ~p"/sessions/#{session.id}"
        {:ok, view, _html} = live(conn, path)
        %{view: view, session: session, form: unquote(form)}
      end

      test "keeps a message with no answer, and a repeat is delivered once", context do
        %{view: view, session: session, form: form} = context

        while_slow(session, fn -> submit(view, form, "Archive the old tasks", @key) end)

        assert has_element?(view, "#attachments-pending-notice", "will not be delivered twice")
        refute_push_event(view, "composer:clear", %{}, 50)

        submit(view, form, "Archive the old tasks", @key)
        assert_push_event(view, "composer:clear", %{})
        refute has_element?(view, "#attachments-pending-notice")
        assert [_once] = sent(session, "Archive the old tasks")
      end

      test "the same words with another key are another message", context do
        %{view: view, session: session, form: form} = context
        submit(view, form, "Go on", @key)
        submit(view, form, "Go on", @other)
        assert [_, _] = sent(session, "Go on")
      end

      test "a message without a usable key is still sent, each time", context do
        %{view: view, session: session, form: form} = context
        submit(view, form, "No key", "")
        submit(view, form, "No key", "'; not a key")
        assert [_, _] = sent(session, "No key")
      end

      test "files stored for a message with no answer go with the repeat", context do
        %{view: view, session: session, form: form} = context
        upload(view, "shot.png")

        while_slow(session, fn -> submit(view, form, "", @key) end)

        assert [file] = Attachments.list(session.id)
        assert has_element?(view, "#{form}[data-unconfirmed]")
        assert File.exists?(Attachments.path(file))

        submit(view, form, "", @key)
        refute has_element?(view, "#{form}[data-unconfirmed]")
        assert [^file] = Attachments.list(session.id)

        assert [%{payload: %{"attachments" => [%{"id" => id}]}}] =
                 for(
                   e <- Sessions.list_events(session.id),
                   e.type == "input_queued",
                   e.payload["attachments"],
                   do: e
                 )

        assert id == file.id
      end

      test "files of a message with no answer are shown and go with no other", context do
        %{view: view, session: session, form: form} = context
        upload(view, "shot.png")
        while_slow(session, fn -> submit(view, form, "Look at this", @key) end)

        assert [file] = Attachments.list(session.id)
        item = "#attachments-pending-#{file.id}"
        assert has_element?(view, item <> "[data-state=unconfirmed]", "shot.png")
        assert has_element?(view, "#attachments-pending-status", "1 file attached.")

        # Another message neither takes them nor loses them.
        submit(view, form, "What is the time?", @other)
        assert has_element?(view, "#attachments-pending-notice", "belong to an earlier message")
        assert has_element?(view, item)
        assert sent(session, "What is the time?") == []

        view |> element(item <> "-remove") |> render_click()
        refute has_element?(view, "#attachments-pending")
        submit(view, form, "What is the time?", @other)

        assert [event] = sent(session, "What is the time?")
        refute event.payload["attachments"]
        # The first message may have arrived with it.
        assert File.exists?(Attachments.path(file))
      end
    end
  end

  test "a message is kept when joseph's session is too slow to start", %{conn: conn} = context do
    {:ok, view, _html} = live(conn, ~p"/")

    # Not started yet, as the page finds it when the message is sent.
    status = fn status ->
      Repo.update_all(where(Sessions.Session, id: ^context.joseph.id), set: [status: status])
    end

    status.("queued")

    while_slow(context.joseph, fn ->
      submit(view, "#message-form", "Are you there?", @key)
      assert has_element?(view, "#attachments-pending-notice", "Not sent yet")
    end)

    status.("idle")
    assert sent(context.joseph, "Are you there?") == []

    submit(view, "#message-form", "Are you there?", @key)
    assert [_] = sent(context.joseph, "Are you there?")
    refute has_element?(view, "#attachments-pending-notice")
  end

  test "the same words as a reply to another message are not taken for a repeat", context do
    %{conn: conn, joseph: joseph} = context
    {:ok, one} = Tasks.notify_user(Sessions.get_session(joseph.id), "Merge the first?", nil, [])
    {:ok, two} = Tasks.notify_user(Sessions.get_session(joseph.id), "Merge the second?", nil, [])
    {:ok, view, _html} = live(conn, ~p"/")

    for event <- [one, two] do
      render_hook(view, "reply", %{"key" => "question:#{event.session_id}:#{event.seq}"})
      submit(view, "#message-form", "Yes, merge", @key)
    end

    assert [_, _] = sent(joseph, "Yes, merge")
  end

  for page <- [:joseph, :task] do
    test "an answer to a permission request that gets no answer leaves #{page}'s page as it is",
         %{conn: conn, task: task} do
      asking =
        Task.async(fn ->
          Sessions.request_permission(task.id, %{tool_name: "Bash", tool_input: %{command: "ls"}})
        end)

      [request] = wait_for(fn -> Sessions.open_permissions() end)
      allow = "#allow-#{task.id}-#{request.seq}"

      {:ok, view, _html} =
        live(conn, if(unquote(page) == :joseph, do: ~p"/", else: ~p"/sessions/#{task.id}"))

      assert has_element?(view, allow)

      while_slow(task, fn ->
        view |> element(allow) |> render_click()
        assert has_element?(view, "#flash-error", "did not answer in time")
      end)

      # The session took the answer once it could, and the page shows it.
      assert {:ok, %{behavior: "allow"}} = Task.await(asking)
      assert eventually_gone?(view, allow)
    end
  end

  defp eventually_gone?(view, selector),
    do: wait_for(fn -> if has_element?(view, selector), do: [], else: :gone end) == :gone

  defp wait_for(fun, tries \\ 100) do
    case fun.() do
      [] when tries > 0 -> Process.sleep(10) && wait_for(fun, tries - 1)
      found -> found
    end
  end
end
