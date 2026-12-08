defmodule Joseph.TerminalTest do
  # Attaches to a real tmux session that runs a shell.
  use Joseph.DataCase

  @moduletag :tmux

  import Joseph.SessionHelpers

  alias Joseph.Harness.Tmux
  alias Joseph.Terminal

  setup do
    session = create_session()
    dir = Path.join(System.tmp_dir!(), "joseph-term-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    :ok = Tmux.start(session, ["env", "PS1=$ ", "sh"], dir, %{})
    # Time for the shell to print its prompt.
    Process.sleep(200)

    on_exit(fn ->
      Tmux.kill(session)
      File.rm_rf!(dir)
    end)

    %{id: session.id, session: session}
  end

  # Collects output until it contains `text`.
  defp output_with(id, text, seen \\ "") do
    if seen =~ text do
      seen
    else
      assert_receive {:terminal_output, ^id, bytes}, 2_000
      output_with(id, text, seen <> bytes)
    end
  end

  # Attaches from another process, which stays until it is told to stop.
  defp attach_elsewhere(id, client_id) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:attached, Terminal.attach(id, client_id)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:attached, {:ok, _}}, 2_000
    pid
  end

  test "a client gets the screen as it is, then the output", %{id: id} do
    assert {:ok, %{snapshot: snapshot, cols: 200, rows: 50, controller: nil}} =
             Terminal.attach(id, "a")

    assert String.starts_with?(snapshot, "\ec")
    assert snapshot =~ "$"

    assert :ok = Terminal.input(id, "a", "echo hello-$((40 + 2))\r")
    assert output_with(id, "hello-42") =~ "hello-42"

    assert {:ok, %{snapshot: later}} = Terminal.attach(id, "b")
    assert later =~ "hello-42"
  end

  test "a snapshot restores the modes of a full-screen program", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")

    :ok =
      Terminal.input(
        id,
        "a",
        "printf '\\033[?1049h\\033[?1000h\\033[?1006h\\033[?2004hFULL'; read x\r"
      )

    output_with(id, "FULL")

    assert {:ok, %{snapshot: snapshot}} = Terminal.attach(id, "b")
    assert snapshot =~ "\e[?1049h"
    assert snapshot =~ "\e[?1000h"
    assert snapshot =~ "\e[?1006h"
    assert snapshot =~ "\e[?2004h"
    assert snapshot =~ "FULL"
  end

  test "input of any length and any bytes arrives intact", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")
    text = String.duplicate("é0123456789", 60)

    :ok = Terminal.input(id, "a", "printf '%s' '#{text}' | wc -c\r")
    assert output_with(id, "\r720\r\n") =~ "720"
  end

  test "every client sees a resize", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")

    assert :ok = Terminal.resize(id, "a", 100, 30)
    assert_receive {:terminal_resized, ^id, 100, 30}

    :ok = Terminal.input(id, "a", "stty size\r")
    assert output_with(id, "30 100") =~ "30 100"

    assert {:ok, %{cols: 100, rows: 30}} = Terminal.attach(id, "b")
  end

  test "the client in control is the only one that can type or resize", %{id: id} do
    {:ok, _} = Terminal.attach(id, "watcher")
    other = attach_elsewhere(id, "driver")

    assert :ok = Terminal.take_control(id, "driver")
    assert_receive {:terminal_control, ^id, "driver"}

    assert {:error, :locked} = Terminal.input(id, "watcher", "echo no\r")
    assert {:error, :locked} = Terminal.resize(id, "watcher", 90, 20)
    assert :ok = Terminal.input(id, "driver", "echo yes\r")
    output_with(id, "yes")

    # Control goes when the client that holds it leaves.
    send(other, :stop)
    assert_receive {:terminal_control, ^id, nil}, 2_000
    assert :ok = Terminal.input(id, "watcher", "echo mine\r")
  end

  test "clients are told when the session ends", %{id: id, session: session} do
    {:ok, _} = Terminal.attach(id, "a")
    Tmux.kill(session)

    assert_receive {:terminal_closed, ^id}, 2_000
    assert {:error, :not_running} = Terminal.attach(id, "a")
  end

  test "a session with no agent has no terminal" do
    assert {:error, :not_running} = Terminal.attach(create_session().id, "a")
    assert {:error, :not_running} = Terminal.input(Ecto.UUID.generate(), "a", "x")
  end
end
