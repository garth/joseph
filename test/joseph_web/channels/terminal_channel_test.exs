defmodule JosephWeb.TerminalChannelTest do
  # Attaches to a real tmux session that runs a shell.
  use Joseph.DataCase

  @moduletag :tmux

  import Phoenix.ChannelTest
  import Joseph.DeviceHelpers
  import Joseph.SessionHelpers

  alias Joseph.Auth
  alias Joseph.Harness.Tmux
  alias JosephWeb.{TerminalChannel, UserSocket}

  @endpoint JosephWeb.Endpoint

  setup do
    session = create_session()
    :ok = Tmux.start(session, ["env", "PS1=$ ", "sh"], System.tmp_dir!())
    wait_for_prompt(session)
    on_exit(fn -> Tmux.kill(session) end)

    {:ok, socket} = connect(UserSocket, %{})
    device = log_in()
    # The helpers below join as this device.
    Process.put(:device, device.id)
    %{id: session.id, socket: socket, device: device}
  end

  defp log_in do
    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Test browser")
    device
  end

  defp token(id), do: TerminalChannel.token(id, Process.get(:device))

  defp attach(socket, id, client \\ "a", token \\ nil) do
    params = %{"token" => token || token(id), "client" => client}
    subscribe_and_join(socket, TerminalChannel, "terminal:" <> id, params)
  end

  test "joining needs the token of that session", %{id: id, socket: socket} do
    other = create_session()

    assert {:error, %{reason: "unauthorised"}} = attach(socket, id, "a", "nonsense")

    assert {:error, %{reason: "unauthorised"}} =
             attach(socket, id, "a", token(other.id))

    assert {:error, %{reason: "not_running"}} = attach(socket, other.id)
  end

  describe "a device that is logged out" do
    # Leaves the test alive when the channel goes.
    defp watch(channel) do
      Process.unlink(channel.channel_pid)
      Process.monitor(channel.channel_pid)
    end

    test "has its open terminals closed at once, and nobody else's", %{
      id: id,
      socket: socket,
      device: device
    } do
      other = log_in()
      {:ok, _, channel} = attach(socket, id, "a")
      {:ok, second_socket} = connect(UserSocket, %{})
      {:ok, _, second} = attach(second_socket, id, "b")
      {:ok, other_socket} = connect(UserSocket, %{})

      {:ok, _, kept} =
        attach(other_socket, id, "c", TerminalChannel.token(id, other.id))

      refs = Enum.map([channel, second], &watch/1)
      :ok = Auth.revoke_device(device.id, other)
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, :normal}, 1_000)

      # Nothing typed after that reaches the shell.
      push(channel, "input", %{"data" => "echo late-$((6 * 7))\r"})
      ref = push(kept, "input", %{"data" => "echo kept-$((6 * 7))\r"})
      assert_reply ref, :ok
      refute output_with("kept-42") =~ "late-42"
    end

    test "cannot join again with the token it had", %{id: id, socket: socket, device: device} do
      token = token(id)
      :ok = Auth.revoke_device(device.id)
      assert {:error, %{reason: "unauthorised"}} = attach(socket, id, "a", token)
    end

    test "is found out by the next look when the broadcast never came", %{
      id: id,
      socket: socket,
      device: device
    } do
      Application.put_env(:joseph, TerminalChannel, recheck: 30)
      on_exit(fn -> Application.delete_env(:joseph, TerminalChannel) end)
      {:ok, _, channel} = attach(socket, id)
      ref = watch(channel)
      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 100

      device |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Joseph.Repo.update!()
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 1_000
    end
  end

  test "an open terminal is use of its device, and does not bring back one that is logged out",
       %{id: id, socket: socket, device: device} do
    Application.put_env(:joseph, TerminalChannel, recheck: 30)
    on_exit(fn -> Application.delete_env(:joseph, TerminalChannel) end)
    almost_unused(device)
    {:ok, _, channel} = attach(socket, id)
    assert just_used?(device)
    Process.unlink(channel.channel_pid)
    ref = Process.monitor(channel.channel_pid)

    almost_unused(device)
    refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 150
    assert just_used?(device)

    then = unused(device)
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 1_000
    assert last_used(device) == then
    assert {:error, %{reason: "unauthorised"}} = attach(socket, id)
  end

  test "a token that names no device is refused", %{id: id, socket: socket} do
    # As pages were given before 24 December 2026.
    old = Phoenix.Token.sign(@endpoint, "terminal", id)
    assert {:error, %{reason: "unauthorised"}} = attach(socket, id, "a", old)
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
      params = %{"token" => token(id), "client" => client}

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
