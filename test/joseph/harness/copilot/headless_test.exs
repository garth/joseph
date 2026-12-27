defmodule Joseph.Harness.Copilot.HeadlessTest do
  use ExUnit.Case, async: false

  alias Joseph.Harness.Copilot.{Catalogue, Headless}

  # A stand-in for `copilot --headless --stdio` that writes the answers in
  # $ANSWERS, framed, and then waits for its input to close.
  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args"
  cat "$ANSWERS"
  exec cat > /dev/null
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-headless-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    command = Path.join(dir, "copilot")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, command: command}
  end

  defp answers(dir, messages) do
    path = Path.join(dir, "answers")
    File.write!(path, Enum.map(messages, &Headless.frame/1))
    [{"ANSWERS", path}, {"OUT", dir}]
  end

  test "sends the requests and gives the answers in their order", %{dir: dir, command: command} do
    env =
      answers(dir, [
        # Copilot may send a notification of its own first.
        %{jsonrpc: "2.0", method: "session.event", params: %{}},
        %{jsonrpc: "2.0", id: 2, error: %{code: -32_000, message: "Not signed in"}},
        %{jsonrpc: "2.0", id: 1, result: %{"message" => "pong"}}
      ])

    assert {:ok, [{:ok, %{"message" => "pong"}}, {:error, "Not signed in"}]} =
             Headless.call([{"ping", %{}}, {"account.getQuota", %{}}],
               command: command,
               cd: dir,
               env: env
             )

    assert File.read!(Path.join(dir, "args")) == "--headless\n--stdio\n--no-auto-update\n"
  end

  test "gives up when an answer does not come in time", %{dir: dir, command: command} do
    env = answers(dir, [%{jsonrpc: "2.0", id: 1, result: %{}}])

    assert {:error, :timeout} =
             Headless.call([{"ping", %{}}, {"models.list", %{}}],
               command: command,
               cd: dir,
               env: env,
               timeout: 300
             )
  end

  test "says how the server ended when it ends before answering", %{dir: dir} do
    command = Path.join(dir, "failing")
    File.write!(command, "#!/bin/sh\nexit 3\n")
    File.chmod!(command, 0o755)

    assert {:error, {:exited, 3}} = Headless.call([{"ping", %{}}], command: command, cd: dir)
  end

  test "no more than the limit of what a server writes ever reaches the mailbox", %{dir: dir} do
    # A server gone wrong, writing 100 MiB at once and not reading.
    command = Path.join(dir, "flood")
    File.write!(command, "#!/bin/sh\nhead -c 104857600 /dev/zero\nexec cat > /dev/null\n")
    File.chmod!(command, 0o755)

    port = Headless.spawn_server(command, cd: dir, timeout: 10_000)
    Process.sleep(1_500)
    Port.close(port)

    received =
      Stream.repeatedly(fn ->
        receive do
          {^port, {:data, data}} -> byte_size(data)
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(&is_integer/1)
      |> Enum.sum()

    assert received <= 32 * 1024 * 1024 + 1
    assert received > 0
  end

  # ExUnit's own limit is a minute, less than the call is given below.
  @tag timeout: 150_000
  test "leaves nothing from the server in the caller's mailbox", %{dir: dir, command: command} do
    # A server gone wrong, sending notification after notification, more
    # than the limit on the whole, faster than they are read.
    note =
      Headless.frame(%{
        jsonrpc: "2.0",
        method: "x",
        params: %{"p" => String.duplicate("a", 4000)}
      })

    path = Path.join(dir, "answers")
    File.write!(path, List.duplicate(note, div(40 * 1024 * 1024, IO.iodata_length(note))))

    assert {:error, :too_large} =
             Headless.call([{"ping", %{}}],
               command: command,
               cd: dir,
               env: [{"ANSWERS", path}, {"OUT", dir}],
               # The limit must be what ends the call; a slow machine
               # must not let the deadline get there first.
               timeout: 120_000
             )

    refute_received {_port, {:data, _}}
    refute_received {_port, {:exit_status, _}}
  end

  test "says so when there is no copilot command", %{dir: dir} do
    assert {:error, :no_command} =
             Headless.call([{"ping", %{}}], command: Path.join(dir, "missing"), cd: dir)
  end

  test "does not run in a default folder that fails the check", %{dir: dir, command: command} do
    runtime = Path.join(dir, "runtime")
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(runtime)
    File.mkdir_p!(elsewhere)
    File.ln_s!(elsewhere, Path.join(runtime, "copilot-rpc"))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:dir, message}} =
                 Headless.call([{"ping", %{}}], command: command, runtime: runtime)

        assert message =~ "symbolic link"
      end)

    assert log =~ "Copilot's headless server is not run"
    refute File.exists?(Path.join(dir, "args"))
  end

  test "reads messages split across chunks" do
    [one, two] =
      Enum.map(
        [%{id: 1, result: 1}, %{id: 2, result: 2}],
        &IO.iodata_to_binary(Headless.frame(&1))
      )

    data = one <> two
    # Fed a byte at a time, and in two pieces cut inside the header.
    bytes = for <<byte <- data>>, do: <<byte>>

    {messages, _reader} =
      Enum.reduce(bytes, {[], Headless.reader()}, fn byte, {messages, reader} ->
        {:ok, new, reader} = Headless.feed(reader, byte)
        {messages ++ new, reader}
      end)

    assert [%{"id" => 1}, %{"id" => 2}] = messages

    {first, rest} = String.split_at(data, 10)
    assert {:ok, [], reader} = Headless.feed(Headless.reader(), first)
    assert {:ok, [%{"id" => 1}, %{"id" => 2}], _} = Headless.feed(reader, rest)
  end

  test "refuses a header, a message or an answer that is too large" do
    assert {:error, :too_large} =
             Headless.feed(Headless.reader(), "Content-Length: 5" <> String.duplicate(" ", 9000))

    assert {:error, :too_large} =
             Headless.feed(Headless.reader(), "Content-Length: 999999999\r\n\r\n{")

    assert {:error, :bad_header} = Headless.feed(Headless.reader(), "Nothing: 1\r\n\r\n{}")

    # Many small messages that add up to too much.
    frame =
      IO.iodata_to_binary(
        Headless.frame(%{method: "x", params: String.duplicate("a", 4_000_000)})
      )

    assert {:error, :too_large} =
             Enum.reduce_while(1..10, {:ok, [], Headless.reader()}, fn _, {:ok, _, reader} ->
               case Headless.feed(reader, frame) do
                 {:ok, _messages, _reader} = ok -> {:cont, ok}
                 error -> {:halt, error}
               end
             end)
  end

  test "keeps only the first answer to a request it sent", %{dir: dir, command: command} do
    env =
      answers(dir, [
        %{jsonrpc: "2.0", id: 7, result: %{"not" => "asked"}},
        %{jsonrpc: "2.0", id: 1, result: %{"first" => true}},
        %{jsonrpc: "2.0", id: 1, result: %{"first" => false}}
      ])

    assert {:ok, [{:ok, %{"first" => true}}]} =
             Headless.call([{"ping", %{}}], command: command, cd: dir, env: env)
  end

  test "passes the configured Copilot folder on", %{dir: dir, command: command} do
    File.write!(command, """
    #!/bin/sh
    printf '%s' "$COPILOT_HOME" > "$OUT/home"
    cat "$ANSWERS"
    exec cat > /dev/null
    """)

    Application.put_env(:joseph, Joseph.Harness.Copilot, home: Path.join(dir, "home"))
    on_exit(fn -> Application.delete_env(:joseph, Joseph.Harness.Copilot) end)
    env = answers(dir, [%{jsonrpc: "2.0", id: 1, result: %{}}])

    assert {:ok, _} = Headless.call([{"ping", %{}}], command: command, cd: dir, env: env)
    assert File.read!(Path.join(dir, "home")) == Path.join(dir, "home")
  end

  describe "the catalogue" do
    test "takes each model's id and efforts, and leaves out a disabled one" do
      models = [
        %{"id" => "auto", "name" => "Auto"},
        %{
          "id" => "claude-sonnet-5.5",
          "name" => "Claude Sonnet 5.5",
          "policy" => %{"state" => "enabled"},
          "supportedReasoningEfforts" => ["low", "medium", "high", "xhigh", "max"]
        },
        %{"id" => "gpt-6.1-terra", "supportedReasoningEfforts" => ["low", "high"]},
        %{"id" => "grok-old", "policy" => %{"state" => "disabled"}},
        %{"name" => "No id"}
      ]

      assert Catalogue.parse(models) == [
               %{id: "auto", name: "Auto", efforts: []},
               %{
                 id: "claude-sonnet-5.5",
                 name: "Claude Sonnet 5.5",
                 efforts: ~w(low medium high xhigh max)
               },
               %{id: "gpt-6.1-terra", name: nil, efforts: ~w(low high)}
             ]
    end

    test "falls back to the list copilot help config prints" do
      text = """
        `logLevel`: log level for CLI; defaults to "default".

        `model`: AI model to use for Copilot CLI; can be changed with /model command.
          - "claude-sonnet-5.5"
          - "gpt-5.6-luna"

        `contextTier`: context window tier.
      """

      assert Catalogue.help_models(text) == [
               %{id: "claude-sonnet-5.5", name: nil, efforts: []},
               %{id: "gpt-5.6-luna", name: nil, efforts: []}
             ]
    end
  end

  test "does not run the server without a dd that can cap its output",
       %{dir: dir, command: command} do
    env = answers(dir, [%{jsonrpc: "2.0", id: 1, result: %{}}])

    # No dd at all.
    assert {:error, {:dd, :not_found}} =
             Headless.call([{"ping", %{}}],
               command: command,
               cd: dir,
               env: env,
               dd: Path.join(dir, "no-such-dd")
             )

    # A dd that does not take the options the cap needs, as BSD's.
    bsd = Path.join(dir, "dd")

    File.write!(bsd, """
    #!/bin/sh
    case "$*" in *iflag=count_bytes*) echo "dd: unknown iflag count_bytes" >&2; exit 1;; esac
    exec cat
    """)

    File.chmod!(bsd, 0o755)

    assert {:error, {:dd, {1, "dd: unknown iflag count_bytes"}}} =
             Headless.call([{"ping", %{}}], command: command, cd: dir, env: env, dd: bsd)

    # The server was never started.
    refute File.exists?(Path.join(dir, "args"))
  end
end
