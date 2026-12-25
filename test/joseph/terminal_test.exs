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
    :ok = Tmux.start(session, ["env", "PS1=$ ", "sh"], dir)
    wait_for_prompt(session)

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
        pass_on_copies(test, client_id)
      end)

    assert_receive {:attached, {:ok, _}}, 2_000
    pid
  end

  defp pass_on_copies(test, client_id) do
    receive do
      :stop ->
        :ok

      {:terminal_clipboard, _id, _text} = copy ->
        send(test, {:elsewhere, client_id, copy})
        pass_on_copies(test, client_id)
    end
  end

  # The mouse as the page reports it to a program that has asked for it.
  defp drag(id, client_id \\ "a"),
    do: :ok = Terminal.input(id, client_id, "\e[<0;3;4M\e[<32;9;4M\e[<0;9;4m")

  defp click(id) do
    :ok = Terminal.input(id, "a", "\e[<0;3;4M")
    :ok = Terminal.input(id, "a", "\e[<0;3;4m")
  end

  # Has the shell wait for Enter before it runs `command`, so that the
  # mouse can be used in between.
  defp on_enter(id, command) do
    :ok = Terminal.input(id, "a", "echo wait-$((1 + 1)); read -r _; #{command}\r")
    output_with(id, "wait-2")
  end

  # Has the shell print `text`, so that it is on the screen, as text a
  # user selects is.
  defp show(id, text) do
    :ok = Terminal.input(id, "a", "printf '%s\\n' '#{text}'; echo shown-$((1 + 1))\r")
    output_with(id, "shown-2")
  end

  # A paste buffer made by a program somewhere on the host.
  defp load_buffer(text) do
    path = Path.join(System.tmp_dir!(), "joseph-buffer-#{System.unique_integer([:positive])}")
    File.write!(path, text)
    {_, 0} = System.cmd(Tmux.executable(), ["-L", Tmux.socket(), "load-buffer", path])
    File.rm!(path)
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

  # What is typed goes to tmux as commands, which it would log for any agent
  # to read, a password at a prompt that does not show it included. The log
  # can be on when a terminal is opened, if no agent has started since.
  test "tmux keeps no log of what is typed, in a terminal opened with the log on", %{id: id} do
    set_limit = ["-L", Tmux.socket(), "set-option", "-s", "message-limit", "1000"]
    {_, 0} = System.cmd(Tmux.executable(), set_limit)
    {:ok, _} = Terminal.attach(id, "a")
    assert :ok = Terminal.input(id, "a", "echo é-$((40 + 2))\r")
    assert output_with(id, "é-42") =~ "é-42"

    # With the limit at 0 a log that is only hidden reads as empty too.
    {_, 0} = System.cmd(Tmux.executable(), set_limit)

    assert {logged, 0} =
             System.cmd(Tmux.executable(), ["-L", Tmux.socket(), "show-messages"],
               stderr_to_stdout: true
             )

    # The log is on again, and has nothing from before.
    assert logged =~ "show-messages"
    refute logged =~ "send-keys"
  end

  test "a terminal works when tmux refuses to turn off its message log, with a warning", %{id: id} do
    # tmux with an option it does not have in place of the real one.
    wrapper = Path.join(System.tmp_dir!(), "refusing-tmux-#{System.unique_integer([:positive])}")
    tmux = System.find_executable("tmux")

    File.write!(wrapper, """
    #!/bin/sh
    case "$*" in
      *" -C "*) sed -u s/message-limit/no-such-option/ | "#{tmux}" "$@" ;;
      *) exec "#{tmux}" "$@" ;;
    esac
    """)

    File.chmod!(wrapper, 0o755)
    config = Application.get_env(:joseph, Tmux)
    Application.put_env(:joseph, Tmux, Keyword.put(config, :command, wrapper))

    on_exit(fn ->
      Application.put_env(:joseph, Tmux, config)
      File.rm(wrapper)
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Terminal.attach(id, "a")
        assert :ok = Terminal.input(id, "a", "echo hello-$((40 + 2))\r")
        assert output_with(id, "hello-42") =~ "hello-42"
      end)

    assert log =~ "did not turn off its message log"
    refute log =~ "no-such-option"
  end

  test "the terminal process tags its log lines with the session", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")
    [{pid, _}] = Registry.lookup(Joseph.Terminal.Registry, id)
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    assert %{session_id: ^id} = dictionary[:"$logger_metadata$"]
  end

  test "a snapshot restores the modes of a full-screen program", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")

    :ok =
      Terminal.input(
        id,
        "a",
        "printf '\\033[?1049h\\033[?1000h\\033[?1006h\\033[?2004hFU%s' LL; read x\r"
      )

    # The word is in two parts in the command, so that this waits for the
    # program to print it and not for the shell to echo the command.
    output_with(id, "FULL")

    assert {:ok, %{snapshot: snapshot}} = Terminal.attach(id, "b")
    assert snapshot =~ "\e[?1049h"
    assert snapshot =~ "\e[?1000h"
    assert snapshot =~ "\e[?1006h"
    assert snapshot =~ "\e[?2004h"
    assert snapshot =~ "FULL"
  end

  test "a snapshot is of one moment, while the program goes on changing the screen", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")

    # A program that goes to the alternate screen and back without a
    # pause. It is in a file so that the shell's echo of the command does
    # not hold the words that tell the two screens apart.
    script =
      Path.join(System.tmp_dir!(), "joseph-term-flip-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(script) end)

    File.write!(script, """
    printf 'ORDINARY\\n'
    while :; do
      printf '\\033[?1049hALTERNATE'
      printf '\\033[?1049l'
    done
    """)

    :ok = Terminal.input(id, "a", "sh #{script}\r")
    output_with(id, "ALTERNATE")

    for n <- 1..100 do
      assert {:ok, %{snapshot: snapshot}} = Terminal.attach(id, "again-#{n}")
      alternate? = snapshot =~ "\e[?1049h"

      # The modes and the text are those of the same screen.
      if snapshot =~ "ALTERNATE", do: assert(alternate?)
      if snapshot =~ "ORDINARY", do: refute(alternate?)
    end
  end

  test "input of any length and any bytes arrives intact", %{id: id} do
    {:ok, _} = Terminal.attach(id, "a")
    text = String.duplicate("é0123456789", 60)

    :ok = Terminal.input(id, "a", "printf '%s' '#{text}' | wc -c\r")
    assert output_with(id, "\r720\r\n") =~ "720"
  end

  describe "copying" do
    test "the tmux server takes no copies from OSC 52, from the start of a session", %{
      session: session,
      id: id
    } do
      show = fn ->
        {out, 0} =
          System.cmd(Tmux.executable(), [
            "-L",
            Tmux.socket(),
            "show-options",
            "-s",
            "set-clipboard"
          ])

        out
      end

      assert show.() == "set-clipboard external\n"

      # A tmux server that an older release told otherwise.
      {_, 0} =
        System.cmd(Tmux.executable(), [
          "-L",
          Tmux.socket(),
          "set-option",
          "-s",
          "set-clipboard",
          "on"
        ])

      {:ok, _} = Terminal.attach(id, "a")
      assert show.() == "set-clipboard external\n"
      assert Tmux.alive?(session)
    end

    test "what a program copies after a drag reaches the client that dragged", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      other = attach_elsewhere(id, "b")
      show(id, "copied #{id}")
      show(id, "by buffer é")
      on_enter(id, "printf 'copied %s\\nby buffer é' #{id} | tmux load-buffer -w -")

      drag(id)
      :ok = Terminal.input(id, "a", "\r")

      text = "copied #{id}\nby buffer é"
      assert_receive {:terminal_clipboard, ^id, ^text}, 2_000
      refute_receive {:elsewhere, "b", {:terminal_clipboard, _, _}}, 300
      send(other, :stop)
    end

    test "a double click counts as a selection, and one click does not", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")

      click(id)
      load_buffer("after one click")
      refute_receive {:terminal_clipboard, ^id, _text}, 700

      show(id, "after two")
      click(id)
      click(id)
      load_buffer("after two")
      assert_receive {:terminal_clipboard, ^id, "after two"}, 2_000
    end

    test "a buffer that comes without a selection reaches nobody", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")

      :ok =
        Terminal.input(id, "a", "printf planted | tmux load-buffer -w -; echo done-$((1 + 1))\r")

      output_with(id, "done-2")
      refute_receive {:terminal_clipboard, ^id, _text}, 300
    end

    test "a selection lets one copy through", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      show(id, "selected")
      show(id, "planted")
      drag(id)
      load_buffer("selected")
      assert_receive {:terminal_clipboard, ^id, "selected"}, 2_000

      load_buffer("planted")
      refute_receive {:terminal_clipboard, ^id, _text}, 300
    end

    test "a selection in one terminal lets nothing through in another", %{id: id} do
      other = create_session()
      :ok = Tmux.start(other, ["env", "PS1=$ ", "sh"], System.tmp_dir!())
      on_exit(fn -> Tmux.kill(other) end)
      other = other.id
      {:ok, _} = Terminal.attach(id, "a")
      {:ok, _} = Terminal.attach(other, "a")

      show(id, "from anywhere")
      drag(id)
      load_buffer("from anywhere")
      assert_receive {:terminal_clipboard, ^id, "from anywhere"}, 2_000
      refute_receive {:terminal_clipboard, ^other, _text}, 300
    end

    test "a selection lets through only text that its terminal shows", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      show(id, "one line")
      show(id, "and another")

      # As a program in another session could, in the moment after.
      drag(id)
      load_buffer("made-up-token-123")
      refute_receive {:terminal_clipboard, ^id, _text}, 500

      load_buffer("one  line\nand another")
      assert_receive {:terminal_clipboard, ^id, "one  line\nand another"}, 2_000
    end

    test "an OSC 52 sequence copies nothing, even after a selection", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      encoded = Base.encode64("by osc 52 #{id}")
      on_enter(id, "printf '\\033]52;c;#{encoded}\\007'; echo done-$((1 + 1))")
      drag(id)
      :ok = Terminal.input(id, "a", "\r")

      output_with(id, "done-2")
      refute_receive {:terminal_clipboard, ^id, _text}, 300
      {buffers, _} = System.cmd(Tmux.executable(), ["-L", Tmux.socket(), "list-buffers"])
      refute buffers =~ "by osc 52"
    end

    test "a message Joseph types into the session is not a copy", %{id: id, session: session} do
      {:ok, _} = Terminal.attach(id, "a")

      dir =
        Path.join(System.tmp_dir!(), "joseph-term-submit-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      :ok = Tmux.submit(session, "echo typed-$((2 + 3))", dir)

      output_with(id, "typed-5")
      refute_receive {:terminal_clipboard, ^id, _text}, 300
    end

    test "a copy that is too large is refused, and said to be", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      drag(id)
      load_buffer(String.duplicate("a", 1_000_001))

      assert_receive {:terminal_clipboard_refused, ^id, :too_large}, 5_000
      refute_received {:terminal_clipboard, ^id, _text}
    end
  end

  describe "pasting" do
    test "a paste is typed as it is when the program has not asked for the marks", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      # With no echo, all that shows is what cat was given.
      :ok = Terminal.input(id, "a", "stty -echo; echo ready; cat -v\r")
      output_with(id, "ready\r\n")

      assert :ok = Terminal.paste(id, "a", "one\ntwo\r\nthree\n")

      assert output_with(id, "three\r\n") =~ "one\r\ntwo\r\nthree\r\n"
    end

    test "a paste goes between the marks when the program has asked for them", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      :ok = Terminal.input(id, "a", "stty -echo; printf '\\033[?2004h'; echo ready; cat -v\r")
      output_with(id, "ready\r\n")

      assert :ok = Terminal.paste(id, "a", "one\ntwo\e[201~ more\n")
      :ok = Terminal.input(id, "a", "\r")

      # The end mark in the text has gone, so the one that shows is the
      # real one, after the last line.
      assert output_with(id, "^[[201~\r\n") =~ "^[[200~one\r\ntwo more\r\n^[[201~\r\n"
    end

    test "a paste is in its place among what is typed", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      :ok = Terminal.input(id, "a", "stty -echo; echo ready; cat -v\r")
      output_with(id, "ready\r\n")

      :ok = Terminal.input(id, "a", "a")
      :ok = Terminal.paste(id, "a", "b")
      :ok = Terminal.input(id, "a", "c\r")

      assert output_with(id, "c\r\n") =~ "abc\r\n"
    end

    test "only a client that may type can paste, and not too much", %{id: id} do
      {:ok, _} = Terminal.attach(id, "a")
      other = attach_elsewhere(id, "b")

      assert {:error, :too_large} = Terminal.paste(id, "a", String.duplicate("a", 1_000_001))

      :ok = Terminal.take_control(id, "b")
      assert {:error, :locked} = Terminal.paste(id, "a", "x")
      send(other, :stop)
    end

    test "the frame of a paste" do
      assert Terminal.paste_frame("a\nb\r\nc", false) == "a\rb\rc"
      assert Terminal.paste_frame("a\nb", true) == "\e[200~a\rb\e[201~"
      # An end mark in the text, however it is hidden, does not survive.
      assert Terminal.paste_frame("a\e[201~b", true) == "\e[200~ab\e[201~"
      assert Terminal.paste_frame("a\e[20\e[201~1~b", true) == "\e[200~ab\e[201~"
    end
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

  test "clients are told how many are attached, counted by ID", %{id: id} do
    assert {:ok, %{clients: 1}} = Terminal.attach(id, "a")

    other = attach_elsewhere(id, "b")
    assert_receive {:terminal_clients, ^id, 2}

    # A second connection of the same client does not count again.
    again = attach_elsewhere(id, "b")
    refute_receive {:terminal_clients, ^id, _}, 200

    send(again, :stop)
    refute_receive {:terminal_clients, ^id, _}, 200

    send(other, :stop)
    assert_receive {:terminal_clients, ^id, 1}, 2_000
  end

  test "control is let go when the clients come down to one", %{id: id} do
    {:ok, _} = Terminal.attach(id, "driver")
    watcher = attach_elsewhere(id, "watcher")
    assert_receive {:terminal_clients, ^id, 2}

    :ok = Terminal.take_control(id, "driver")
    assert_receive {:terminal_control, ^id, "driver"}

    # The watcher leaves: the driver is alone, and the lock goes.
    send(watcher, :stop)
    assert_receive {:terminal_clients, ^id, 1}, 2_000
    assert_receive {:terminal_control, ^id, nil}, 2_000

    # A newcomer finds no controller.
    assert {:ok, %{controller: nil, clients: 2}} =
             Task.async(fn -> Terminal.attach(id, "newcomer") end) |> Task.await()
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
