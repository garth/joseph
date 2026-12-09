defmodule JosephWeb.TerminalChannelTest do
  # Attaches to a real tmux session that runs a shell.
  use Joseph.DataCase

  @moduletag :tmux

  import Phoenix.ChannelTest
  import Joseph.SessionHelpers

  alias Joseph.Harness.Tmux
  alias JosephWeb.{TerminalChannel, UserSocket}

  @endpoint JosephWeb.Endpoint

  setup do
    session = create_session()
    :ok = Tmux.start(session, ["env", "PS1=$ ", "sh"], System.tmp_dir!(), %{})
    wait_for_prompt(session)
    on_exit(fn -> Tmux.kill(session) end)

    {:ok, socket} = connect(UserSocket, %{})
    %{id: session.id, socket: socket}
  end

  defp attach(socket, id, client \\ "a", token \\ nil) do
    params = %{"token" => token || TerminalChannel.token(id), "client" => client}
    subscribe_and_join(socket, TerminalChannel, "terminal:" <> id, params)
  end

  test "joining needs the token of that session", %{id: id, socket: socket} do
    other = create_session()

    assert {:error, %{reason: "unauthorised"}} = attach(socket, id, "a", "nonsense")

    assert {:error, %{reason: "unauthorised"}} =
             attach(socket, id, "a", TerminalChannel.token(other.id))

    assert {:error, %{reason: "not_running"}} = attach(socket, other.id)
  end

  test "the reply is a snapshot, and typing comes back as output", %{id: id, socket: socket} do
    assert {:ok, %{snapshot: snapshot, cols: 200, rows: 50, controller: nil}, socket} =
             attach(socket, id)

    assert Base.decode64!(snapshot) =~ "$"

    ref = push(socket, "input", %{"data" => "echo it-$((6 * 7))\r"})
    assert_reply ref, :ok

    assert output_with("it-42") =~ "it-42"
  end

  test "resize and control reach every window", %{id: id, socket: socket} do
    {:ok, _, first} = attach(socket, id, "a")
    {:ok, other_socket} = connect(UserSocket, %{})
    {:ok, _, second} = attach(other_socket, id, "b")

    ref = push(first, "resize", %{"cols" => 90, "rows" => 25})
    assert_reply ref, :ok
    assert_push "resized", %{cols: 90, rows: 25}

    ref = push(first, "take_control", %{})
    assert_reply ref, :ok
    assert_push "control", %{controller: "a"}

    ref = push(second, "input", %{"data" => "x"})
    assert_reply ref, :error, %{reason: :locked}
  end

  describe "the number of windows attached" do
    # Each window has a transport process of its own, which passes on to
    # the test what the window is sent, marked with the window's ID.
    defp window(id, client) do
      test = self()
      relay = spawn_link(fn -> relay(test, client) end)
      {:ok, socket} = connect(UserSocket, %{})
      params = %{"token" => TerminalChannel.token(id), "client" => client}

      {:ok, reply, channel} =
        Phoenix.ChannelTest.join(
          %{socket | transport_pid: relay},
          TerminalChannel,
          "terminal:" <> id,
          params
        )

      # A window that goes must not take the test with it.
      Process.unlink(channel.channel_pid)
      {channel, reply}
    end

    defp relay(test, client) do
      receive do
        %Phoenix.Socket.Message{event: event, payload: payload} ->
          send(test, {:window, client, event, payload})

        # Replies are passed on as they are, for assert_reply.
        %Phoenix.Socket.Reply{} = reply ->
          send(test, reply)

        _other ->
          :ok
      end

      relay(test, client)
    end

    test "two windows, the controller leaving, the watcher leaving and a third joining",
         %{id: id} do
      {a_channel, %{clients: 1, controller: nil}} = window(id, "a")
      {b_channel, %{clients: 2, controller: nil}} = window(id, "b")
      assert_receive {:window, "a", "clients", %{count: 2}}, 2_000

      # Without a controller either window may type.
      ref = push(a_channel, "input", %{"data" => ":\r"})
      assert_reply ref, :ok
      ref = push(b_channel, "input", %{"data" => ":\r"})
      assert_reply ref, :ok

      # a takes control; b is locked out of typing and resizing.
      ref = push(a_channel, "take_control", %{})
      assert_reply ref, :ok
      assert_receive {:window, "b", "control", %{controller: "a"}}, 2_000
      ref = push(b_channel, "input", %{"data" => "x"})
      assert_reply ref, :error, %{reason: :locked}
      ref = push(b_channel, "resize", %{"cols" => 80, "rows" => 20})
      assert_reply ref, :error, %{reason: :locked}

      # A third window is told who has control and how many are attached.
      {c_channel, %{clients: 3, controller: "a"}} = window(id, "c")
      assert_receive {:window, "a", "clients", %{count: 3}}, 2_000
      assert_receive {:window, "b", "clients", %{count: 3}}, 2_000

      # The controller leaves: control goes, and the others are told.
      close(a_channel)
      assert_receive {:window, "b", "clients", %{count: 2}}, 2_000
      assert_receive {:window, "b", "control", %{controller: nil}}, 2_000
      assert_receive {:window, "c", "control", %{controller: nil}}, 2_000

      # b takes control; then the watcher c leaves, and b is alone.
      ref = push(b_channel, "take_control", %{})
      assert_reply ref, :ok
      assert_receive {:window, "c", "control", %{controller: "b"}}, 2_000
      close(c_channel)
      assert_receive {:window, "b", "clients", %{count: 1}}, 2_000
      assert_receive {:window, "b", "control", %{controller: nil}}, 2_000

      # Alone, b may type and resize as before.
      ref = push(b_channel, "resize", %{"cols" => 80, "rows" => 20})
      assert_reply ref, :ok
    end
  end

  test "what a program copies is pushed, and a paste is typed", %{id: id, socket: socket} do
    {:ok, _, socket} = attach(socket, id)

    ref = push(socket, "input", %{"data" => "printf 'for the browser' | tmux load-buffer -\r"})
    assert_reply ref, :ok
    assert_push "clipboard", %{text: "for the browser"}, 2_000

    ref = push(socket, "input", %{"data" => "stty -echo; echo ready; cat -v\r"})
    assert_reply ref, :ok
    output_with("ready\r\n")

    ref = push(socket, "paste", %{"text" => "pasted\nhere\n"})
    assert_reply ref, :ok
    assert output_with("here\r\n") =~ "pasted\r\nhere\r\n"

    ref = push(socket, "paste", %{"text" => String.duplicate("a", 1_000_001)})
    assert_reply ref, :error, %{reason: :too_large}

    ref = push(socket, "paste", %{"text" => 1})
    assert_reply ref, :error, %{reason: "bad_request"}
  end

  defp output_with(text, seen \\ "") do
    if seen =~ text do
      seen
    else
      assert_push "output", %{data: data}, 2_000
      output_with(text, seen <> Base.decode64!(data))
    end
  end
end
