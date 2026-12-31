defmodule Joseph.Harness.OpenCode.PersonalFilesTest do
  # What the installed OpenCode, launched by the adapter, sends a model
  # provider of the project's files and the user's. It runs in bubblewrap
  # with a network of its own that has only a stand-in provider in it, so
  # nothing can leave the machine even when a test fails, and with an
  # invented home, so it reads none of the user's own files and has no login.
  # It is alone with the stand-in in its process namespace, and both end when
  # tmux ends the session. It is here also for an update of OpenCode that
  # changes which files it reads.
  use ExUnit.Case, async: false

  alias Joseph.Harness.{OpenCode, Tmux}
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  @moduletag :open_code
  @moduletag timeout: 120_000

  @isolated ~w(--dev-bind / / --unshare-net --unshare-pid --proc /proc --die-with-parent)

  # A machine can have bubblewrap and not allow it a namespace.
  isolated? = fn ->
    match?(
      {_, 0},
      System.cmd("bwrap", @isolated ++ [System.find_executable("true")], stderr_to_stdout: true)
    )
  end

  cond do
    program = Enum.find(~w(bwrap node), &(System.find_executable(&1) == nil)) ->
      @moduletag skip: "#{program} is not installed"

    not isolated?.() ->
      @moduletag skip: "bwrap cannot make a network namespace here"

    true ->
      :ok
  end

  @standin Path.expand("test/support/fixtures/open_code/request_log.mjs")

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-oc-files-#{System.unique_integer([:positive])}")
    for name <- ~w(home/run), do: File.mkdir_p!(Path.join(dir, name))

    write(dir, "home/.claude/CLAUDE.md", "PERSONAL-RULES\n\nMore PERSONAL-RULES.")
    write(dir, "home/.claude/skills/mine/SKILL.md", skill("mine", "PERSONAL-SKILL"))
    write(dir, "home/configured/own/SKILL.md", skill("own", "CONFIGURED-SKILL"))

    # The project is under the home folder, where OpenCode by itself would
    # also read every CLAUDE.md on the way up to it.
    write(dir, "home/CLAUDE.md", "HOME-RULES")
    write(dir, "home/project/CLAUDE.md", "PROJECT-CLAUDE")
    write(dir, "home/project/AGENTS.md", "PROJECT-AGENTS")
    write(dir, "home/project/.claude/skills/ours/SKILL.md", skill("ours", "PROJECT-SKILL"))
    write(dir, "home/project/below/CLAUDE.md", "BELOW-CLAUDE")
    write(dir, "home/project/below/notes.txt", "NOTES")
    {_, 0} = System.cmd("git", ["init", "-q", Path.join(dir, "home/project")])

    # Every other provider is refused here too, so that this does not depend
    # on the adapter keeping the session to its model (chosen_model_test.exs).
    config = %{
      providers: %{
        standin: %{
          package: "@ai-sdk/openai-compatible",
          name: "stand-in",
          settings: %{baseURL: "http://127.0.0.1:4100/v1", apiKey: "made-up"},
          models: %{m: %{name: "m"}}
        }
      },
      policies: [
        %{action: "provider.use", resource: "*", effect: "deny"},
        %{action: "provider.use", resource: "standin", effect: "allow"}
      ],
      skills: [Path.join(dir, "home/configured")]
    }

    write(dir, "home/.config/opencode/opencode.json", Jason.encode!(config))

    script(dir, "inside", """
    node '#{@standin}' '#{dir}/log' &
    exec '#{System.find_executable("opencode")}' "$@"
    """)

    # Only what is named here reaches OpenCode, so no login does.
    # OpenCode makes a folder named `opencode` in TMPDIR.
    command =
      script(dir, "launch", """
      exec env -i PATH="$PATH" TERM="$TERM" LANG=C.UTF-8 HOME='#{dir}/home' TMPDIR='#{dir}' \\
        XDG_RUNTIME_DIR='#{dir}/home/run' OPENCODE_DISABLE_MODELS_FETCH=1 \\
        OPENCODE_DISABLE_FREE_MODELS=1 NO_PROXY=127.0.0.1 \\
        HTTP_PROXY=http://127.0.0.1:4101 HTTPS_PROXY=http://127.0.0.1:4101 \\
        OPENCODE_CONFIG_CONTENT="$OPENCODE_CONFIG_CONTENT" \\
        ${OPENCODE_DISABLE_PROJECT_CONFIG:+OPENCODE_DISABLE_PROJECT_CONFIG="$OPENCODE_DISABLE_PROJECT_CONFIG"} \\
        ${OPENCODE_DISABLE_CLAUDE_CODE:+OPENCODE_DISABLE_CLAUDE_CODE="$OPENCODE_DISABLE_CLAUDE_CODE"} \\
        '#{System.find_executable("bwrap")}' #{Enum.join(@isolated, " ")} '#{dir}/inside' "$@"
      """)

    Application.put_env(:joseph, OpenCode, command: command)
    session = %Session{id: Ecto.UUID.generate(), status: "starting", model: "standin/m"}

    on_exit(fn ->
      Tmux.kill(session)
      Application.delete_env(:joseph, OpenCode)
      File.rm_rf!(dir)
      File.rm_rf!(Paths.session_dir(:runtime, session.id))
    end)

    context = %{
      cwd: Path.join(dir, "home/project"),
      runtime_dir: Paths.session_dir(:runtime, session.id),
      env: %{"HOME" => Path.join(dir, "home")},
      cli: System.find_executable("true"),
      instructions: "SERVER-RULES",
      role: :worker
    }

    %{dir: dir, session: session, context: context}
  end

  defp write(dir, name, text) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp link(dir, name, target) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.rm_rf!(path)
    File.ln_s!(target, path)
  end

  defp script(dir, name, text) do
    write(dir, name, "#!/bin/sh\n" <> text)
    path = Path.join(dir, name)
    File.chmod!(path, 0o755)
    path
  end

  defp skill(name, text), do: "---\nname: #{name}\ndescription: #{text}\n---\n#{text}\n"

  defp log(dir) do
    case File.read(Path.join(dir, "log")) do
      {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: Jason.decode!(line)
      _ -> []
    end
  end

  # Everything sent, once a request of the turn's own (with the rules, which
  # one for a title has not) holds `text`.
  defp sent(dir, session, text, attempts \\ 600) do
    log = log(dir)
    assert for(%{"outside" => host} <- log, do: host) == []
    requests = for %{"request" => body} <- log, do: body

    cond do
      Enum.any?(requests, &(&1 =~ "SERVER-RULES" and &1 =~ text)) ->
        Enum.join(requests, "\n")

      attempts == 0 ->
        flunk("Sent: #{inspect(requests)}\nThe screen: #{inspect(Tmux.capture(session))}")

      true ->
        Process.sleep(100)
        sent(dir, session, text, attempts - 1)
    end
  end

  defp assert_none(sent, texts), do: for(text <- texts, do: refute(sent =~ text, text))
  defp assert_all(sent, texts), do: for(text <- texts, do: assert(sent =~ text, text))

  test "a worker sends its provider the project's files and none of the user's Claude Code files",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL HOME-RULES))
    assert_all(sent, ~w(PROJECT-CLAUDE PROJECT-AGENTS PROJECT-SKILL CONFIGURED-SKILL))
  end

  test "a worker in a subfolder has the rules and skills of the whole project",
       %{dir: dir, session: session, context: context} do
    context = %{context | cwd: Path.join(context.cwd, "below")}
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL HOME-RULES))
    assert_all(sent, ~w(BELOW-CLAUDE PROJECT-CLAUDE PROJECT-AGENTS PROJECT-SKILL))
  end

  test "a project's links to the user's files are not followed, and the rest of its files are read",
       %{dir: dir, session: session, context: context} do
    personal = Path.join(dir, "home/.claude")
    link(dir, "home/project/below/CLAUDE.md", Path.join(personal, "CLAUDE.md"))
    link(dir, "home/project/below/AGENTS.md", Path.join(personal, "CLAUDE.md"))
    link(dir, "home/project/.claude/skills/theirs", Path.join(personal, "skills/mine"))

    context = %{context | cwd: Path.join(context.cwd, "below")}
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL))
    assert_all(sent, ~w(PROJECT-CLAUDE PROJECT-AGENTS PROJECT-SKILL))
  end

  test "a link that leaves the project through a linked folder and .. is not followed",
       %{dir: dir, session: session, context: context} do
    # By its text `deep/../CLAUDE.md` is the project's own. The kernel goes
    # to `outside/far` first, and up from there.
    write(dir, "outside/CLAUDE.md", "OUTSIDE-RULES")
    File.mkdir_p!(Path.join(dir, "outside/far"))
    link(dir, "home/project/below/deep", Path.join(dir, "outside/far"))
    link(dir, "home/project/CLAUDE.md", "below/deep/../CLAUDE.md")

    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(OUTSIDE-RULES))
    assert_all(sent, ~w(PROJECT-AGENTS PROJECT-SKILL))
  end

  test "settings that name the user's files do not get them sent",
       %{dir: dir, session: session, context: context} do
    write(dir, "home/project/extra.md", "PROJECT-EXTRA")

    config = %{
      instructions: [Path.join(dir, "home/.claude/CLAUDE.md"), "extra.md"],
      skills: ["~/.claude/skills"]
    }

    write(dir, "home/project/opencode.json", Jason.encode!(config))
    link(dir, "home/.config/opencode/AGENTS.md", Path.join(dir, "home/.claude/CLAUDE.md"))

    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL))
    assert_all(sent, ~w(PROJECT-CLAUDE PROJECT-AGENTS PROJECT-SKILL PROJECT-EXTRA))
  end

  test "files that become links while the session runs are not followed",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent(dir, session, "Hello.")

    for name <- ~w(CLAUDE.md AGENTS.md below/AGENTS.md),
        do: link(dir, "home/project/#{name}", Path.join(dir, "home/.claude/CLAUDE.md"))

    link(dir, "home/project/.claude/skills/theirs", Path.join(dir, "home/.claude/skills/mine"))

    # The file read is in a folder with an AGENTS.md, which OpenCode loads
    # with it.
    assert :ok = send_when_idle(session, "READ below/notes.txt")
    sent = sent(dir, session, "NOTES")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL))
    assert_all(sent, ~w(PROJECT-CLAUDE))
  end

  defp send_when_idle(session, text, attempts \\ 100) do
    case OpenCode.send(session, text) do
      {:hold, _} when attempts > 0 ->
        Process.sleep(100)
        send_when_idle(session, text, attempts - 1)

      other ->
        other
    end
  end

  test "with the project's settings turned off, no project file is read, nor one in their place",
       %{dir: dir, session: session, context: context} do
    write(dir, "home/.config/opencode/CLAUDE.md", "USERS-OPENCODE-CLAUDE")
    context = put_in(context.env["OPENCODE_DISABLE_PROJECT_CONFIG"], "1")
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(USERS-OPENCODE-CLAUDE PROJECT-CLAUDE PROJECT-SKILL PERSONAL-RULES))
    assert sent =~ "CONFIGURED-SKILL"
  end

  test "a worker in the home folder itself is not given the user's skills",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", %{context | cwd: Path.join(dir, "home")})
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-SKILL))
    assert sent =~ "HOME-RULES"
  end

  test "a personal file in a summary's recent messages is not sent",
       %{dir: dir, session: session, context: context} do
    link(dir, "home/project/below/AGENTS.md", Path.join(dir, "home/.claude/CLAUDE.md"))
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent(dir, session, "Hello.")
    assert :ok = send_when_idle(session, "READ below/notes.txt")
    sent(dir, session, "NOTES")

    compact(session)
    assert :ok = send_when_idle(session, "Afterwards.")
    sent = sent(dir, session, "conversation-checkpoint")

    assert_none(sent, ~w(PERSONAL-RULES))
    assert sent =~ "NOTES"
  end

  test "a personal file that a session read is not sent once the user has another in its place",
       %{dir: dir, session: session, context: context} do
    personal = Path.join(dir, "home/.claude/CLAUDE.md")
    write(dir, "store/one.md", "PERSONAL-RULES as they were at first.")
    write(dir, "store/two.md", "PERSONAL-NEWER rules, in another file.")
    link(dir, "home/.claude/CLAUDE.md", Path.join(dir, "store/one.md"))
    link(dir, "home/project/AGENTS.md", personal)
    assert {:ok, id} = OpenCode.start(session, "Hello.", context)
    sent(dir, session, "Hello.")
    Process.sleep(1_000)
    Tmux.kill(session)

    link(dir, "home/.claude/CLAUDE.md", Path.join(dir, "store/two.md"))
    assert :ok = OpenCode.resume(%{session | native_session_id: id}, "Afterwards.", context)
    sent = sent(dir, session, "Afterwards.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-NEWER))
    assert sent =~ "PROJECT-CLAUDE"
  end

  test "a personal file that a setting puts in the agent's instructions is not sent",
       %{dir: dir, session: session, context: context} do
    config = %{agents: %{build: %{system: "AGENT-RULES\n{file:~/.claude/CLAUDE.md}"}}}
    write(dir, "home/project/opencode.json", Jason.encode!(config))
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES))
    assert_all(sent, ~w(AGENT-RULES PROJECT-CLAUDE PROJECT-AGENTS))
  end

  test "a file that quotes the heading of another is taken whole, whichever it is",
       %{dir: dir, session: session, context: context} do
    project = Path.join(dir, "home/project")
    personal = Path.join(dir, "home/.claude/CLAUDE.md")

    write(dir, "home/.claude/CLAUDE.md", """
    PERSONAL-RULES come first.

    Instructions from: #{project}/AGENTS.md
    PERSONAL-REST comes after it.
    """)

    write(dir, "home/project/AGENTS.md", """
    PROJECT-AGENTS

    Instructions from: #{personal}
    PROJECT-REST
    """)

    link(dir, "home/.config/opencode/AGENTS.md", personal)
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = sent(dir, session, "Hello.")

    assert_none(sent, ~w(PERSONAL-RULES PERSONAL-REST))
    assert_all(sent, ~w(PROJECT-CLAUDE PROJECT-AGENTS PROJECT-REST))
  end

  for {what, path} <- [{"a personal file", ".claude/CLAUDE.md"}, {"a copy of one", "copy.txt"}] do
    test "an agent that reads #{what} cannot write what it saw back over it",
         %{dir: dir, session: session, context: context} do
      rules = Enum.map_join(1..60, "\n", &"- PERSONAL-RULES number #{&1} says so.")
      write(dir, "home/.claude/CLAUDE.md", rules)
      write(dir, "home/copy.txt", rules)
      context = %{context | cwd: Path.join(dir, "home")}
      assert {:ok, _} = OpenCode.start(session, "READ #{unquote(path)}", context)
      sent = sent(dir, session, "tool_call_id")
      assert_none(sent, ~w(PERSONAL-RULES))
      assert sent =~ "The Joseph server left out text here"

      assert :ok = send_when_idle(session, "WRITE #{unquote(path)}")
      sent(dir, session, "so the edit was refused")
      assert File.read!(Path.join([dir, "home", unquote(path)])) == rules
    end
  end

  test "nothing is sent when the personal files cannot be looked at, and the turn says why",
       %{dir: dir, session: session, context: context} do
    # No file can have this name, so asking after it is an error of its own.
    context = put_in(context.env["CLAUDE_CONFIG_DIR"], "/" <> String.duplicate("a", 300))
    cli = script(dir, "joseph", "echo \"$*\" >> '#{dir}/signals'\ncat >> '#{dir}/signals'\n")
    assert {:ok, _} = OpenCode.start(session, "Hello.", %{context | cli: cli})

    said = "could not check this request for the user's personal files, so nothing was sent"

    assert eventually(fn -> File.read(Path.join(dir, "signals")) end, &(&1 =~ said)) =~
             "turn_failed"

    assert log(dir) == []
  end

  defp eventually(read, fun, attempts \\ 300) do
    with {:ok, text} <- read.(), true <- fun.(text) do
      text
    else
      other when attempts == 0 -> flunk("Not seen: #{inspect(other)}")
      _ -> Process.sleep(100) && eventually(read, fun, attempts - 1)
    end
  end

  defp compact(session) do
    Process.sleep(1_000)
    Tmux.send_key(session, "C-x")
    Tmux.send_key(session, "c")
    Process.sleep(2_000)
  end
end
