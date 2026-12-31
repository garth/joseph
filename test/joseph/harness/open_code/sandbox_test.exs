defmodule Joseph.Harness.OpenCode.SandboxTest do
  # The installed OpenCode in the sandbox for tasks (`Joseph.Sandbox`), and
  # what it sends a model provider from there: whether the server's plugin
  # loads, sends the brief and keeps the user's personal text back inside
  # too. The sandbox is made in a network that has only a stand-in provider
  # in it, so nothing can leave the machine even when a test fails. Every
  # file and folder is the test's own.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside

  alias Joseph.Harness
  alias Joseph.Harness.{OpenCode, Tmux}
  alias Joseph.Harness.OpenCode.Transcript
  alias Joseph.Sandbox
  alias Joseph.Workspaces.Git.Dirs

  @moduletag :open_code
  @moduletag timeout: 120_000

  # A network with nothing in it. The process namespace stays the machine's,
  # since the server looks for the agent by the number bubblewrap gives.
  @alone ~w(--dev-bind / / --unshare-net --die-with-parent)

  alone? = fn ->
    match?(
      {_, 0},
      System.cmd("bwrap", @alone ++ ~w(bwrap --unshare-user --dev-bind / / true),
        stderr_to_stdout: true
      )
    )
  end

  cond do
    program = Enum.find(~w(bwrap node), &(System.find_executable(&1) == nil)) ->
      @moduletag skip: "#{program} is not installed"

    not alone?.() ->
      @moduletag skip: "bwrap cannot make a sandbox in a network of its own here"

    true ->
      :ok
  end

  @standin Path.expand("test/support/fixtures/open_code/request_log.mjs")

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-oc-sandbox-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    auth_file = Path.join(dir, "auth.json")
    File.write!(auth_file, "[]")

    # What the server runs as bubblewrap: the launch of an agent gets the
    # stand-in provider beside it, and the server's other questions do not.
    command = Path.join(dir, "bwrap")

    stand_in(command, """
    #!/bin/sh
    case " $* " in
      *" --args 9 "*) ;;
      *) exec '#{bwrap()}' "$@" ;;
    esac
    exec '#{bwrap()}' #{Enum.join(@alone, " ")} /bin/sh -c '
      node "$1" "$2/log" >/dev/null 2>&1 7>&- 8>&- 9>&- &
      echo $! > "$2/provider"
      shift 2
      exec "$@"
    ' sh '#{@standin}' '#{dir}' '#{bwrap()}' "$@"
    """)

    task =
      task(%{".claude/CLAUDE.md" => "PERSONAL-RULES\n\nMore PERSONAL-RULES.\n"},
        command: command,
        opencode_auth_file: auth_file
      )

    on_exit(fn ->
      Tmux.kill(task.session)
      stop_provider(dir)
      Application.delete_env(:joseph, OpenCode)
      File.rm_rf!(dir)
    end)

    opencode = "opencode" |> System.find_executable() |> Dirs.real()
    Application.put_env(:joseph, OpenCode, command: opencode)

    # The user's folder for Claude Code is one the policy gives, so the
    # personal file is there to be read inside.
    write_policy("sandbox:\n  folders:\n    all:\n      - #{task.home}/.claude\n")

    Map.merge(task, %{
      log: Path.join(dir, "log"),
      auth_file: auth_file,
      opencode: opencode,
      session: %{task.session | model: "standin/m"}
    })
  end

  # Only the process this test started, and only while it is still that one.
  defp stop_provider(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "provider")),
         pid = String.trim(text),
         {:ok, line} <- File.read("/proc/#{pid}/cmdline"),
         true <- String.contains?(line, dir) do
      System.cmd("kill", [pid], stderr_to_stdout: true)
    end
  end

  defp launch(session, home) do
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])

    # The settings send the personal file by its name, and a copy of it is in
    # the project for the agent to read.
    personal = Path.join(home, ".claude/CLAUDE.md")
    File.cp!(personal, Path.join(launch.cwd, "copy.txt"))

    settings = %{
      instructions: [personal],
      providers: %{
        standin: %{
          package: "@ai-sdk/openai-compatible",
          name: "stand-in",
          settings: %{baseURL: "http://127.0.0.1:4100/v1", apiKey: "made-up"},
          models: %{m: %{name: "m"}}
        }
      }
    }

    File.write!(Path.join(launch.cwd, "opencode.json"), Jason.encode!(settings))
    File.write!(Path.join(launch.cwd, "AGENTS.md"), "PROJECT-AGENTS\n")

    env = %{
      "HOME" => home,
      "OPENCODE_DISABLE_MODELS_FETCH" => "1",
      "OPENCODE_DISABLE_FREE_MODELS" => "1",
      "NO_PROXY" => "127.0.0.1",
      "HTTP_PROXY" => "http://127.0.0.1:4101",
      "HTTPS_PROXY" => "http://127.0.0.1:4101"
    }

    cli = "true" |> System.find_executable() |> Dirs.real()

    %{launch | env: Map.merge(launch.env, env), cli: cli, instructions: "SERVER-RULES"}
    |> Map.put(:role, :worker)
  end

  # Everything sent, once a request with the server's rules holds `text`.
  defp sent(%{log: log, session: session}, text) do
    read = fn ->
      case File.read(log) do
        {:ok, text} -> for line <- String.split(text, "\n", trim: true), do: Jason.decode!(line)
        _ -> []
      end
    end

    wait_for(
      fn ->
        requests = for %{"request" => body} <- read.(), do: body

        if Enum.any?(requests, &(&1 =~ "SERVER-RULES" and &1 =~ text)),
          do: Enum.join(requests, "\n")
      end,
      1200
    ) || flunk("Sent: #{inspect(read.())}\nThe screen: #{inspect(Tmux.capture(session))}")
  end

  test "the plugin sends the brief from inside, and the user's personal text stays out",
       %{session: session, home: home} = context do
    personal = Path.join(home, ".claude/CLAUDE.md")
    launch = launch(session, home)
    folder = Path.dirname(personal)
    assert {folder, folder} in pairs(launch.sandbox.args, "--ro-bind")
    assert {:ok, "ses_" <> _} = OpenCode.start(session, "READ copy.txt", launch)

    # The plugin alone sends the first message, so it loaded. OpenCode then
    # read the file, and the plugin took its text out of what went on.
    sent = sent(context, "tool_call_id")
    assert sent =~ "READ copy.txt"
    assert sent =~ "PROJECT-AGENTS"
    assert sent =~ "The Joseph server left out text here"
    refute sent =~ "PERSONAL-RULES"

    # The message is gone from the task's home once OpenCode has it, and the
    # server types the next one only then.
    first = Path.join(Sandbox.home(session.id), ".joseph-first-message")
    assert wait_for(fn -> not File.exists?(first) end)
    assert wait_for(fn -> OpenCode.send(session, "Afterwards.") == :ok end)
    refute sent(context, "Afterwards.") =~ "PERSONAL-RULES"
  end

  test "the server reads the conversation while the agent has it open, and makes nothing",
       %{session: session, home: home} = context do
    # The export has the task's folder and nothing the policy gives, so
    # OpenCode is where every sandbox has it: in the Nix store.
    launch = launch(session, home)
    started = %{session | native_session_id: OpenCode.native_id(session)}
    task_home = Sandbox.home(session.id)

    all = fn ->
      for path <- Path.wildcard(Path.join(task_home, "**"), match_dot: true),
          not String.ends_with?(path, ["-wal", "-shm"]),
          do: path
    end

    # Before there is a conversation there is no database, and none is made.
    before = all.()
    assert Transcript.export(started) == {:error, :missing}
    assert all.() == before

    assert {:ok, native_id} = OpenCode.start(session, "FIRST-BRIEF", launch)
    assert native_id == started.native_session_id
    assert sent(context, "FIRST-BRIEF")
    assert wait_for(fn -> OpenCode.send(session, "Afterwards.") == :ok end)
    assert sent(context, "Afterwards.")

    # What was said last is still in SQLite's write-ahead log.
    wal = Path.join(task_home, ".local/share/opencode/opencode.db-wal")
    assert File.stat!(wal).size > 0
    before = all.()

    said = fn ->
      {:ok, export} = Transcript.export(started)
      text = Jason.encode!(export)
      text =~ "FIRST-BRIEF" and text =~ "Afterwards."
    end

    assert wait_for(said)
    assert all.() -- before == []

    # And afterwards, when the agent has gone.
    assert :ok = OpenCode.stop(session)
    before = all.()
    assert said.()
    assert all.() == before
  end

  test "a resumed task has the sign-in the file holds now, and its conversation",
       %{session: session, home: home, auth_file: auth_file} = context do
    entry = fn id, provider, key ->
      %{
        id: id,
        integrationID: provider,
        label: "default",
        active: true,
        value: %{type: "key", key: key}
      }
    end

    # The keys OpenCode itself says the task has.
    keys = fn ->
      {output, 0} =
        Sandbox.run_in_home(session, context.opencode, ~w(auth export --standalone),
          timeout: 30_000
        )

      for %{"id" => id, "value" => %{"key" => key}} <- Jason.decode!(output), do: {id, key}
    end

    # One is for a provider OpenCode does not know.
    first = [entry.("cred_one", "invented", "sk-one"), entry.("cred_two", "openai", "sk-two")]
    File.write!(auth_file, Jason.encode!(first))
    launch = launch(session, home)
    assert {:ok, native_id} = OpenCode.start(session, "FIRST-BRIEF", launch)
    assert sent(context, "FIRST-BRIEF")
    assert wait_for(fn -> OpenCode.send(session, "Afterwards.") == :ok end)
    assert sent(context, "Afterwards.")
    assert :ok = OpenCode.stop(session)
    assert Enum.sort(keys.()) == [{"cred_one", "sk-one"}, {"cred_two", "sk-two"}]

    # One key was changed since, and the other taken out.
    File.write!(auth_file, Jason.encode!([entry.("cred_one", "invented", "sk-changed")]))
    session = %{session | native_session_id: native_id}
    assert :ok = OpenCode.resume(session, "GO-ON", launch(session, home))
    # The request that has the new message has the first one too.
    requests = context |> sent("GO-ON") |> String.split("\n")
    assert Enum.find(requests, &(&1 =~ "GO-ON")) =~ "FIRST-BRIEF"
    assert :ok = OpenCode.stop(session)
    assert keys.() == [{"cred_one", "sk-changed"}]
  end
end
