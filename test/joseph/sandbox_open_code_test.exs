defmodule Joseph.SandboxOpenCodeTest do
  # Starts a stand-in for the opencode command in the sandbox, in a real
  # tmux, and has it look around from the inside. Every sign-in and
  # secret here is invented and every folder is the test's own.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside

  alias Joseph.Harness
  alias Joseph.Harness.OpenCode
  alias Joseph.Harness.OpenCode.Transcript
  alias Joseph.Sandbox

  @moduletag :tmux
  @moduletag skip: !usable?() && "bubblewrap cannot make a sandbox here"

  @sign_in ~s([{"id":"cred_invented","integrationID":"invented","value":{"key":"sk-invented"}}])

  setup do
    auth_file =
      Path.join(
        System.tmp_dir!(),
        "joseph-test/opencode-auth-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.dirname(auth_file))
    File.write!(auth_file, @sign_in)

    task =
      task(
        %{
          ".local/share/opencode/opencode.db" => "the user's own invented sign-ins",
          ".config/opencode/AGENTS.md" => "invented rules\n",
          ".config/opencode/opencode.json" => ~s({"invented":"settings"}\n),
          ".config/opencode/skills/one/SKILL.md" => "an invented skill\n",
          ".config/opencode/plugins/one.js" => "an invented plugin\n",
          ".secrets/key" => "an invented secret"
        },
        opencode_auth_file: auth_file
      )

    command = Path.join(task.bin, "opencode")
    Application.put_env(:joseph, OpenCode, command: command)

    on_exit(fn ->
      Application.delete_env(:joseph, OpenCode)
      File.rm(auth_file)
    end)

    Map.merge(task, %{command: command, auth_file: auth_file})
  end

  # As `auth import` it keeps what it is given where OpenCode has its
  # database, and refuses a sign-in that says so. As the agent it reports.
  defp script(%{home: home}) do
    reads = [
      Path.join(home, ".local/share/opencode/opencode.db"),
      Path.join(home, ".config/opencode/plugins/one.js"),
      Path.join(home, ".secrets/key")
    ]

    writes = [
      Path.join(home, ".config/opencode/AGENTS.md"),
      Path.join(home, ".config/opencode/opencode.json"),
      Path.join(home, ".config/opencode/skills/one/SKILL.md")
    ]

    """
    #!/bin/sh
    data="$HOME/.local/share/opencode"
    if [ "$1 $2" = "auth import" ]; then
      mkdir -p "$data" && cat > "$data/imported"
      if grep -q refuse "$data/imported"; then echo "Expected a valid sign-in" >&2; exit 1; fi
      echo "Imported 1 credential"
      exit 0
    fi
    out="$JOSEPH_FILES_DIR"
    {
      echo "home=$HOME"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
      echo "arguments:$*"
      echo "imported=$(cat "$data/imported")"
      echo "data holds:$(ls -A "$data" | tr '\\n' ' ')"
      echo "hooks=$(env | grep -c core.hooksPath)"
      echo "rules=$(cat "$HOME/.config/opencode/AGENTS.md")"
      echo "settings=$(cat "$HOME/.config/opencode/opencode.json")"
      echo "skill=$(cat "$HOME/.config/opencode/skills/one/SKILL.md")"
      for path in #{Enum.map_join(reads, " ", &quoted/1)}; do
        cat "$path" >/dev/null 2>&1 && echo "read $path"
      done
      for path in #{Enum.map_join(writes, " ", &quoted/1)}; do
        ( echo x >> "$path" ) 2>/dev/null && echo "wrote $path"
      done
      echo "a note the task left" > "$HOME/note"
    } > "$out/probe.part" 2>&1
    mv "$out/probe.part" "$out/probe"
    exec cat
    """
  end

  test "a sandboxed OpenCode imports the sign-in into a database of its own", context do
    %{session: session, home: home} = context
    stand_in(context.command, script(context))

    assert {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    assert {:ok, "ses_" <> _} = OpenCode.start(session, "the brief", launch)
    lines = probe(session)

    assert line(lines, "home=") == home
    assert line(lines, "arguments:") =~ "--standalone --session ses_#{session.id} --auto"

    # The sign-in is in the task's own database, and the variable that
    # carried it is gone before the agent starts.
    assert line(lines, "imported=") == @sign_in
    assert line(lines, "data holds:") == "imported "
    names = lines |> line("names:") |> String.split()
    assert "OPENCODE_CONFIG_CONTENT" in names
    refute "JOSEPH_OPENCODE_SIGN_IN" in names
    refute "XDG_RUNTIME_DIR" in names
    assert line(lines, "hooks=") == "0"

    # The user's rules, settings and skills are there to read. Their
    # database, plugins and secrets are not.
    assert line(lines, "rules=") == "invented rules"
    assert line(lines, "settings=") == ~s({"invented":"settings"})
    assert line(lines, "skill=") == "an invented skill"
    refute Enum.any?(lines, &String.starts_with?(&1, ["read ", "wrote "]))

    # The sign-in is in no file the launch left, and not on the screen.
    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    assert {:ok, screen} = Joseph.Harness.Tmux.capture(session)
    refute screen =~ "sk-invented"
  end

  test "the server reads a sandboxed conversation with an OpenCode that is sandboxed too",
       context do
    %{session: session, home: home} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    {:ok, native_id} = OpenCode.start(session, "the brief", launch)
    probe(session)
    session = %{session | native_session_id: native_id}

    # A stand-in for the export, in the one folder of the task's that the
    # export's view has beside its home. It says what it can reach.
    tmp = Path.join([Joseph.Paths.get(:sandboxes), session.id, "tmp"])

    stand_in(Path.join(tmp, "opencode-export"), """
    #!/bin/sh
    seen=""
    for path in #{quoted(Path.join(launch.cwd, ".git"))} #{quoted(context.command)} \\
        #{quoted(Path.join(launch.runtime_dir, "instructions.md"))} \\
        #{quoted(Path.join(home, ".secrets/key"))}; do
      [ -e "$path" ] && seen="$seen $path"
    done
    nets=$(grep -c : /proc/net/dev)
    names=$(env | cut -d= -f1 | sort | tr '\\n' ' ')
    printf '{"info":{},"messages":[{"type":"user","time":{"created":1},"text":"%s"}]}' \\
      "args=$* note=$(cat "$HOME/note") seen=$seen nets=$nets names=$names"
    """)

    Application.put_env(:joseph, OpenCode, command: "/tmp/opencode-export")

    assert {:ok, %{"messages" => [%{"text" => text}]}} = Transcript.export(session)
    assert text =~ "args=session export #{native_id} --standalone "
    # It reads the task's own home, and sees nothing of the workspace, the
    # granted folders, the runtime folder or the user's files.
    assert text =~ "note=a note the task left "
    assert text =~ "seen= nets=1 "
    [_, names] = String.split(text, "names=")
    refute Enum.any?(String.split(names), &String.starts_with?(&1, ["JOSEPH_", "RELEASE_"]))
    assert "HOME" in String.split(names)

    assert {:ok, %{entries: [%{text: _}]}} = Transcript.read(session, limit: 5)
  end

  test "with no sign-in to import, or one OpenCode refuses, there is no agent", context do
    %{session: session, auth_file: auth_file} = context
    stand_in(context.command, script(context))

    # A sign-in OpenCode will not import: the agent is not started.
    File.write!(auth_file, ~s(["refuse"]))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    assert {:ok, _id} = OpenCode.start(session, "the brief", launch)
    assert wait_for(fn -> OpenCode.status(session) == :exited end)
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "probe"))

    # An export with no sign-in in it is the operator's word that none is needed.
    File.write!(auth_file, "[]")
    assert {:ok, %{}} = OpenCode.sandbox_needs()

    # A file that is not an export, or no file: nothing is started.
    for text <- [~s({"key": "value"}), "not an export", nil] do
      if text, do: File.write!(auth_file, text), else: File.rm!(auth_file)
      assert OpenCode.sandbox_needs() == {:error, :no_opencode_login}

      assert OpenCode.start(session, "the brief", launch) ==
               {:error, {:sandbox, :no_opencode_login}}
    end

    assert Harness.launch_context(session, OpenCode, []) ==
             {:error, {:sandbox, :no_opencode_login}}

    assert Sandbox.explain(:no_opencode_login) =~ "JOSEPH_SANDBOX_OPENCODE_AUTH_FILE"
  end
end
