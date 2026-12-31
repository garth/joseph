defmodule Joseph.Harness.OpenCode.ChosenModelTest do
  # The installed OpenCode, launched by the adapter, keeps to the model it
  # was given. It runs in bubblewrap with a network of its own that has only
  # the stand-in providers in it, so nothing can leave the machine even when
  # the test fails, and with an invented home, so it has no login to use. It
  # is alone with the stand-in in its process namespace, and both end when
  # tmux ends the session.
  use ExUnit.Case, async: false

  alias Joseph.Harness.{OpenCode, Tmux}
  alias Joseph.Harness.OpenCode.Screen
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  @moduletag :open_code
  @moduletag timeout: 120_000

  for program <- ~w(bwrap node), System.find_executable(program) == nil do
    @moduletag skip: "#{program} is not installed"
  end

  @standin Path.expand("test/support/fixtures/open_code/provider.mjs")

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-oc-model-#{System.unique_integer([:positive])}")
    for name <- ~w(project home/run home/.config/opencode), do: mkdir(dir, name)

    provider = fn name, models ->
      %{
        package: "@ai-sdk/openai-compatible",
        settings: %{baseURL: "http://127.0.0.1:4100/#{name}/v1", apiKey: "made-up"},
        models: Map.new(models, &{&1, %{name: &1}})
      }
    end

    # The agents have models of their own, as a user's settings may.
    config = %{
      providers: %{
        standin: provider.("standin", ~w(m other)),
        second: provider.("second", ~w(x))
      },
      agents: %{
        explore: %{model: "second/x"},
        title: %{model: "standin/other"}
      }
    }

    write(dir, "home/.config/opencode/opencode.json", Jason.encode!(config))

    # `joseph signal`, which notes the signal beside the requests.
    script(dir, "joseph", """
    [ "$1" = signal ] || exit 0
    printf '{"signal":"%s","data":%s}\\n' "$2" "$(cat)" >> '#{dir}/log'
    """)

    script(dir, "inside", """
    node '#{@standin}' '#{dir}/log' &
    exec '#{System.find_executable("opencode")}' "$@"
    """)

    # Only what is named here reaches OpenCode, and of what the adapter sets
    # only what says which models may be used. OpenCode makes a folder named
    # `opencode` in TMPDIR, so nothing here has that name.
    command =
      script(dir, "launch", """
      exec env -i PATH="$PATH" TERM="$TERM" LANG=C.UTF-8 HOME='#{dir}/home' TMPDIR='#{dir}' \\
        XDG_RUNTIME_DIR='#{dir}/home/run' OPENCODE_DISABLE_MODELS_FETCH=1 \\
        NO_PROXY=127.0.0.1 HTTP_PROXY=http://127.0.0.1:4101 HTTPS_PROXY=http://127.0.0.1:4101 \\
        OPENCODE_CONFIG_CONTENT="$OPENCODE_CONFIG_CONTENT" \\
        ${OPENCODE_DISABLE_FREE_MODELS:+OPENCODE_DISABLE_FREE_MODELS="$OPENCODE_DISABLE_FREE_MODELS"} \\
        '#{System.find_executable("bwrap")}' --dev-bind / / --unshare-net --unshare-pid \\
        --proc /proc --die-with-parent '#{dir}/inside' "$@"
      """)

    Application.put_env(:joseph, OpenCode, command: command)
    session = %Session{id: Ecto.UUID.generate(), status: "starting"}

    on_exit(fn ->
      Tmux.kill(session)
      Application.delete_env(:joseph, OpenCode)
      File.rm_rf!(dir)
      File.rm_rf!(Paths.session_dir(:runtime, session.id))
    end)

    context = %{
      cwd: Path.join(dir, "project"),
      # Where `send/3` looks for the launch's first message.
      runtime_dir: Paths.session_dir(:runtime, session.id),
      env: %{},
      cli: Path.join(dir, "joseph"),
      instructions: "Be brief.",
      role: :worker
    }

    %{dir: dir, session: session, context: context}
  end

  defp mkdir(dir, name), do: File.mkdir_p!(Path.join(dir, name))
  defp write(dir, name, text), do: File.write!(Path.join(dir, name), text)

  defp script(dir, name, text) do
    write(dir, name, "#!/bin/sh\n" <> text)
    path = Path.join(dir, name)
    File.chmod!(path, 0o755)
    path
  end

  defp log(dir) do
    case File.read(Path.join(dir, "log")) do
      {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: Jason.decode!(line)
      _ -> []
    end
  end

  # What was noted by the time `done?` holds for it.
  defp log_until(dir, session, done?, attempts \\ 600) do
    log = log(dir)

    cond do
      done?.(log) ->
        log

      attempts == 0 ->
        flunk("Noted: #{inspect(log)}\nThe screen: #{inspect(Tmux.capture(session))}")

      true ->
        Process.sleep(100)
        log_until(dir, session, done?, attempts - 1)
    end
  end

  defp signals(log, name), do: for(%{"signal" => ^name, "data" => data} <- log, do: data)
  defp models(log), do: for(%{"model" => model} <- log, uniq: true, do: model)
  defp sent?(log, text), do: Enum.any?(log, &(&1["model"] && &1["last"] =~ text))
  defp outside(log), do: for(%{"outside" => host} <- log, uniq: true, do: host)

  test "a brief, its title and its subagent all go to the named model, and a later message to a newly chosen one",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "standin/m"}
    assert {:ok, native_id} = OpenCode.start(session, "DELEGATE this.", context)

    log =
      log_until(dir, session, fn log ->
        outside(log) != [] or
          (signals(log, "turn_ended") != [] and sent?(log, "The subagent's work.") and
             sent?(log, "first message"))
      end)

    assert outside(log) == []
    assert models(log) == ["standin/m"]
    assert Enum.all?(signals(log, "turn_started"), &(&1["model"] == "standin/m"))

    :ok = OpenCode.stop(session)
    File.rm!(Path.join(dir, "log"))

    session = %{session | model: "standin/other", native_session_id: native_id}
    assert :ok = OpenCode.resume(session, "And more.", context)
    log = log_until(dir, session, &(outside(&1) != [] or signals(&1, "turn_ended") != []))

    assert outside(log) == []
    assert models(log) == ["standin/other"]
    assert sent?(log, "And more.")
    assert [%{"model" => "standin/other"}] = signals(log, "turn_started")
  end

  test "a brief, its title, its subagent and a later message go to the chosen model without the user's personal files",
       %{dir: dir, session: session, context: context} do
    for name <- ~w(home/.claude/skills/mine project/.claude/skills/ours), do: mkdir(dir, name)
    skill = &"---\nname: #{&1}\ndescription: #{&2}\n---\n#{&2}\n"
    write(dir, "home/.claude/CLAUDE.md", "PERSONAL-RULES of the user.")
    write(dir, "home/.claude/skills/mine/SKILL.md", skill.("mine", "PERSONAL-SKILL"))
    write(dir, "project/.claude/skills/ours/SKILL.md", skill.("ours", "PROJECT-SKILL"))
    write(dir, "project/AGENTS.md", "PROJECT-RULES")

    # Turning Claude Code's files off does not cover settings that name them.
    settings = %{
      instructions: [Path.join(dir, "home/.claude/CLAUDE.md")],
      skills: ["~/.claude/skills"]
    }

    write(dir, "project/opencode.json", Jason.encode!(settings))
    context = %{context | env: %{"HOME" => Path.join(dir, "home")}}
    session = %{session | model: "standin/m"}
    assert {:ok, native_id} = OpenCode.start(session, "DELEGATE this.", context)

    log =
      log_until(dir, session, fn log ->
        outside(log) != [] or
          (signals(log, "turn_ended") != [] and sent?(log, "The subagent's work.") and
             sent?(log, "first message"))
      end)

    assert outside(log) == []
    assert models(log) == ["standin/m"]
    assert_without_personal(log, ["DELEGATE this.", "The subagent's work."])

    :ok = OpenCode.stop(session)
    File.rm!(Path.join(dir, "log"))

    # The plugin sends this message itself, and by now a skill is a link.
    File.ln_s!(
      Path.join(dir, "home/.claude/skills/mine"),
      Path.join(dir, "project/.claude/skills/theirs")
    )

    session = %{session | model: "standin/other", native_session_id: native_id}
    assert :ok = OpenCode.resume(session, "And more.", context)
    log = log_until(dir, session, &(outside(&1) != [] or signals(&1, "turn_ended") != []))

    assert outside(log) == []
    assert models(log) == ["standin/other"]
    assert_without_personal(log, ["And more."])
  end

  # No request holds a personal file, and those that end in one of `texts`
  # say that text was left out and still have the project's own.
  defp assert_without_personal(log, texts) do
    for %{"request" => request} <- log, do: refute(request =~ ~r/PERSONAL-(RULES|SKILL)/)

    for text <- texts do
      assert %{"request" => request} = Enum.find(log, &(&1["model"] && &1["last"] =~ text))
      assert request =~ "The Joseph server left out text here"
      assert request =~ "PROJECT-RULES"
      # The subagent has no `skill` tool, so it is told of no skills.
      if text != "The subagent's work.", do: assert(request =~ "PROJECT-SKILL")
    end
  end

  test "with no model named, a brief goes to a provider the user set up",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    log = log_until(dir, session, &(outside(&1) != [] or signals(&1, "turn_ended") != []))

    assert outside(log) == []
    assert [model] = models(log)
    assert model in ~w(standin/m standin/other second/x)
    assert [%{"model" => ^model}] = signals(log, "turn_started")
  end

  test "a model OpenCode does not have fails the turn, and nothing is sent",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(%{session | model: "standin/gone"}, "Hello.", context)
    log = log_until(dir, session, &(outside(&1) != [] or signals(&1, "turn_failed") != []))

    assert outside(log) == []
    assert models(log) == []
    assert [%{"message" => message}] = signals(log, "turn_failed")
    assert message =~ "OpenCode does not offer standin/gone, the model chosen for this"

    # Nor is anything sent for a message typed after it.
    session = %{session | model: "standin/gone"}
    until_state(session, :prompt)
    assert :ok = deliver(session, "And now?")
    log = log_until(dir, session, &(outside(&1) != [] or length(signals(&1, "turn_failed")) == 2))

    assert outside(log) == []
    assert models(log) == []
    assert %{"message" => ^message} = List.last(signals(log, "turn_failed"))
  end

  test "the terminal shows the new session, and a message typed there goes to it and to its model",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "standin/m"}
    assert {:ok, native_id} = OpenCode.start(session, "Hello.", context)
    log_until(dir, session, &(signals(&1, "turn_ended") != []))

    # OpenCode's home page has no composer that `Screen` takes for one.
    until_state(session, :prompt)
    assert :ok = deliver(session, "And more.")
    log = log_until(dir, session, &(length(signals(&1, "turn_ended")) == 2))

    assert outside(log) == []
    assert models(log) == ["standin/m"]
    assert sent?(log, "And more.")
    assert Enum.all?(signals(log, "turn_started"), &(&1["session_id"] == native_id))
  end

  test "without the plugin nothing is sent, not even what is typed for the task",
       %{dir: dir, session: session, context: context} do
    break_plugin(dir, context)
    session = %{session | model: "standin/gone"}
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    assert "" <> _ = until_screen(session, &(&1 =~ "plugin failed"))

    # Longer than the UI takes to have its models.
    Process.sleep(3000)
    assert {:hold, :first_message} = OpenCode.send(session, "And more.")
    assert log(dir) == []

    # The screen comes to rest, so the server's stall check reports the task.
    assert still?(session, 300)
  end

  # The terminal shows a resumed session, and its composer, whether or not
  # the plugin has loaded.
  test "a resumed session whose plugin does not load is typed nothing",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "standin/m"}
    assert {:ok, native_id} = OpenCode.start(session, "Hello.", context)
    log_until(dir, session, &(signals(&1, "turn_ended") != []))
    :ok = OpenCode.stop(session)
    File.rm!(Path.join(dir, "log"))

    break_plugin(dir, context)
    session = %{session | model: "standin/other", native_session_id: native_id}
    assert :ok = OpenCode.resume(session, "And more.", context)
    until_state(session, :prompt)

    # As the server does, for longer than the UI takes to have its models.
    for _ <- 1..6 do
      assert {:hold, :first_message} = OpenCode.send(session, "Me first.")
      Process.sleep(500)
    end

    assert log(dir) == []
  end

  # The provider's models come a while after the UI has opened, so there is
  # time to send something else before the brief.
  test "a message that comes while the brief waits is sent after it",
       %{dir: dir, session: session, context: context} do
    slow_plugin(dir, context)
    session = %{session | model: "standin/m"}
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    log_until(dir, session, &(signals(&1, "ready") != []))

    assert {:hold, :first_message} = OpenCode.send(session, "And more.")
    assert :ok = deliver(session, "And more.")
    log = log_until(dir, session, &(outside(&1) != [] or sent?(&1, "And more.")))

    assert outside(log) == []
    assert models(log) == ["standin/m"]
    texts = for %{"last" => last, "model" => _} <- log, last =~ ~r/Hello|And more/, do: last
    assert hd(texts) =~ "Hello."
    refute hd(texts) =~ "And more."
  end

  test "an OpenCode started again with the same files does not send the brief again",
       %{dir: dir, session: session, context: context} do
    # Joseph's own launcher runs once, so what it ran is noted, to run again.
    again = Path.join(dir, "again")

    before_opencode(dir, """
    if ! [ -e '#{again}' ]; then
      { export -p; printf "exec '%s'" '#{dir}/launch'; printf " '%s'" "$@"; } > '#{again}'
    fi
    """)

    session = %{session | model: "standin/m"}
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    log_until(dir, session, &(signals(&1, "turn_ended") != []))
    :ok = OpenCode.stop(session)
    File.rm!(Path.join(dir, "log"))

    assert :ok = Tmux.start(session, ["/bin/sh", again], context.cwd)
    log_until(dir, session, &(signals(&1, "ready") != []))
    until_state(session, :prompt)
    assert :ok = deliver(session, "And more.")
    log = log_until(dir, session, &(outside(&1) != [] or signals(&1, "turn_ended") != []))

    assert outside(log) == []
    assert models(log) == ["standin/m"]
    assert Enum.all?(log, &(&1["model"] == nil or &1["last"] =~ "And more."))
  end

  # OpenCode finds a plugin that cannot be loaded.
  defp break_plugin(dir, context) do
    before_opencode(dir, "echo 'throw new Error()' > '#{plugin(context)}'")
  end

  # The plugin waits three seconds after it has made the session, as it does
  # for a model that is not there yet.
  defp slow_plugin(dir, context) do
    before_opencode(
      dir,
      ~s|sed -i 's/if (!text) return/await sleep(3000); &/' '#{plugin(context)}'|
    )
  end

  defp plugin(context), do: Path.join(context.runtime_dir, "plugin/index.js")

  defp before_opencode(dir, command) do
    "#!/bin/sh\n" <> inside = File.read!(Path.join(dir, "inside"))
    script(dir, "inside", command <> "\n" <> inside)
  end

  # Gives a message as the server does, which tries again while it is held.
  defp deliver(session, text, attempts \\ 100) do
    case OpenCode.send(session, text) do
      {:hold, _reason} when attempts > 0 ->
        Process.sleep(100)
        deliver(session, text, attempts - 1)

      answer ->
        answer
    end
  end

  defp still?(_session, 0), do: false

  defp still?(session, attempts) do
    if DateTime.diff(DateTime.utc_now(), OpenCode.last_output(session)) >= 5 do
      true
    else
      Process.sleep(100)
      still?(session, attempts - 1)
    end
  end

  defp until_state(session, state), do: until_screen(session, &(Screen.state(&1) == state))

  defp until_screen(session, done?, attempts \\ 300) do
    {:ok, screen} = Tmux.capture(session, escapes: true)

    cond do
      done?.(screen) ->
        screen

      attempts == 0 ->
        flunk("The screen: #{Screen.plain(screen)}")

      true ->
        Process.sleep(100)
        until_screen(session, done?, attempts - 1)
    end
  end
end
