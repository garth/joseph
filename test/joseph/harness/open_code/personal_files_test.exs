defmodule Joseph.Harness.OpenCode.PersonalFilesTest do
  # The installed OpenCode, launched by the adapter with an invented home,
  # against a stand-in for a model provider that keeps what it is sent.
  # Nothing here leaves the machine or reads the user's own files. It is
  # here for an update of OpenCode that changes which files it reads.
  use ExUnit.Case, async: false

  alias Joseph.Harness.{OpenCode, Tmux}
  alias Joseph.Sessions.Session

  @moduletag :open_code
  @moduletag timeout: 120_000

  defmodule Provider do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(test), do: test

    @impl true
    def call(conn, test) do
      {:ok, body, conn} = read_body(conn, length: 50_000_000)
      if conn.method == "POST", do: send(test, {:sent, body})

      chunk = %{id: "x", object: "chat.completion.chunk", created: 1, model: "m"}
      delta = %{index: 0, delta: %{role: "assistant", content: "Done."}, finish_reason: "stop"}
      event = Jason.encode!(Map.put(chunk, :choices, [delta]))

      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, "data: #{event}\n\ndata: [DONE]\n\n")
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-oc-files-#{System.unique_integer([:positive])}")
    for name <- ~w(runtime home/run), do: File.mkdir_p!(Path.join(dir, name))

    server =
      start_supervised!(
        {Bandit, plug: {Provider, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    provider = %{
      package: "@ai-sdk/openai-compatible",
      name: "stand-in",
      settings: %{baseURL: "http://127.0.0.1:#{port}/v1", apiKey: "made-up"},
      models: %{m: %{name: "m"}}
    }

    write(dir, "home/.claude/CLAUDE.md", "PERSONAL-RULES")
    write(dir, "home/.claude/skills/mine/SKILL.md", skill("mine", "PERSONAL-SKILL"))
    write(dir, "home/configured/own/SKILL.md", skill("own", "CONFIGURED-SKILL"))

    # The project is under the home folder, where OpenCode by itself would
    # also read every CLAUDE.md on the way up to it.
    write(dir, "home/CLAUDE.md", "HOME-RULES")
    write(dir, "home/project/CLAUDE.md", "PROJECT-CLAUDE")
    write(dir, "home/project/AGENTS.md", "PROJECT-AGENTS")
    write(dir, "home/project/.claude/skills/ours/SKILL.md", skill("ours", "PROJECT-SKILL"))
    {_, 0} = System.cmd("git", ["init", "-q", Path.join(dir, "home/project")])

    # OpenCode falls back to its own free models when it cannot use the one
    # it is given, so every other provider is refused here, and the command
    # below has a proxy that does not exist for anything but this machine.
    config = %{
      providers: %{standin: provider},
      policies: [
        %{action: "provider.use", resource: "*", effect: "deny"},
        %{action: "provider.use", resource: "standin", effect: "allow"}
      ],
      skills: [Path.join(dir, "home/configured")]
    }

    write(dir, "home/.config/opencode/opencode.json", Jason.encode!(config))

    # Only what is named here reaches OpenCode, so no login does.
    # OpenCode makes a folder named `opencode` in TMPDIR.
    command = Path.join(dir, "launch")

    File.write!(command, """
    #!/bin/sh
    exec env -i PATH="$PATH" TERM="$TERM" HOME='#{dir}/home' TMPDIR='#{dir}' \\
      XDG_RUNTIME_DIR='#{dir}/home/run' OPENCODE_DISABLE_MODELS_FETCH=1 \\
      OPENCODE_DISABLE_FREE_MODELS=1 NO_PROXY=127.0.0.1 \\
      HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \\
      OPENCODE_CONFIG_CONTENT="$OPENCODE_CONFIG_CONTENT" \\
      ${OPENCODE_DISABLE_CLAUDE_CODE:+OPENCODE_DISABLE_CLAUDE_CODE="$OPENCODE_DISABLE_CLAUDE_CODE"} \\
      '#{System.find_executable("opencode")}' "$@"
    """)

    File.chmod!(command, 0o755)

    Application.put_env(:joseph, OpenCode, command: command)
    session = %Session{id: Ecto.UUID.generate(), status: "starting", model: "standin/m"}

    on_exit(fn ->
      Tmux.kill(session)
      Application.delete_env(:joseph, OpenCode)
      File.rm_rf!(dir)
    end)

    context = %{
      cwd: Path.join(dir, "home/project"),
      runtime_dir: Path.join(dir, "runtime"),
      env: %{},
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

  defp skill(name, text), do: "---\nname: #{name}\ndescription: #{text}\n---\n#{text}\n"

  # The turn's own request: OpenCode also asks for a title, without the rules.
  defp turn(session) do
    receive do
      {:sent, body} -> if body =~ "SERVER-RULES", do: body, else: turn(session)
    after
      60_000 -> flunk("Nothing was sent. The screen: #{inspect(Tmux.capture(session))}")
    end
  end

  test "a worker sends its provider the project's files and none of the user's Claude Code files",
       %{session: session, context: context} do
    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = turn(session)

    for text <- ~w(PERSONAL-RULES PERSONAL-SKILL HOME-RULES), do: refute(sent =~ text, text)

    for text <- ~w(PROJECT-CLAUDE PROJECT-AGENTS PROJECT-SKILL CONFIGURED-SKILL),
        do: assert(sent =~ text, text)
  end

  test "a project's links to the user's Claude Code files are not followed",
       %{dir: dir, session: session, context: context} do
    for {name, target} <- [{"CLAUDE.md", "CLAUDE.md"}, {".claude/skills", "skills"}] do
      path = Path.join(context.cwd, name)
      File.rm_rf!(path)
      File.ln_s!(Path.join([dir, "home/.claude", target]), path)
    end

    assert {:ok, _} = OpenCode.start(session, "Hello.", context)
    sent = turn(session)

    for text <- ~w(PERSONAL-RULES PERSONAL-SKILL), do: refute(sent =~ text, text)
    assert sent =~ "PROJECT-AGENTS"
  end

  test "a worker in the home folder itself is not given the user's skills",
       %{dir: dir, session: session, context: context} do
    home = System.get_env("HOME")
    on_exit(fn -> if home, do: System.put_env("HOME", home), else: System.delete_env("HOME") end)
    System.put_env("HOME", Path.join(dir, "home"))

    assert {:ok, _} = OpenCode.start(session, "Hello.", %{context | cwd: Path.join(dir, "home")})
    sent = turn(session)

    for text <- ~w(PERSONAL-RULES PERSONAL-SKILL), do: refute(sent =~ text, text)
    assert sent =~ "HOME-RULES"
  end
end
