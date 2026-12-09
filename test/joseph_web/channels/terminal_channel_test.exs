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
