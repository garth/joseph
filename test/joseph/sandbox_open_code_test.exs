defmodule Joseph.SandboxOpenCodeTest do
  # Starts a stand-in for the opencode command in the sandbox, in a real
  # tmux, and has it look around from the inside. Every sign-in and
  # secret here is invented and every folder is the test's own.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SandboxHelpers
  import Joseph.SandboxInside
  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.Harness.OpenCode
  alias Joseph.Harness.OpenCode.Transcript
  alias Joseph.Harness.Tmux
  alias Joseph.{Sandbox, Sessions}

  @moduletag :tmux
  @moduletag skip: !usable?() && "bubblewrap cannot make a sandbox here"

  # As `opencode auth export` writes them: an API key, and GitHub
  # Copilot's sign-in, which is one token that is never renewed.
  @sign_in Jason.encode!([
             %{
               "id" => "cred_invented1",
               "integrationID" => "invented",
               "label" => "default",
               "active" => true,
               "value" => %{"type" => "key", "key" => "sk-invented"}
             },
             %{
               "id" => "cred_invented2",
               "integrationID" => "github-copilot",
               "label" => "default",
               "active" => true,
               "value" => %{
                 "type" => "oauth",
                 "methodID" => "device",
                 "refresh" => "gho_invented",
                 "access" => "gho_invented",
                 "expires" => 0
               }
             }
           ])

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
  # database, passes over what is there already, as OpenCode does, and
  # refuses a sign-in that says so. `auth export` prints what is kept, each
  # field on a line of its own, and `api` removes one. As the agent it
  # reports.
  defp script(%{home: home}) do
    reads = [
      Path.join(home, ".local/share/opencode/opencode.db"),
      Path.join(home, ".config/opencode/opencode.json"),
      Path.join(home, ".config/opencode/plugins/one.js"),
      Path.join(home, ".secrets/key")
    ]

    writes = [
      Path.join(home, ".config/opencode/AGENTS.md"),
      Path.join(home, ".config/opencode/skills/one/SKILL.md")
    ]

    """
    #!/bin/sh
    data="$HOME/.local/share/opencode"
    mkdir -p "$data"
    [ "$1" = auth ] || [ "$1" = api ] && [ "$OPENCODE_CONFIG_CONTENT" ] && exit 1
    case "$1 $2" in
      "auth import")
        if [ -s "$data/imported" ]; then echo "Imported 0 credentials, skipped 2 already present"; exit 0; fi
        cat > "$data/imported"
        if grep -q refuse "$data/imported"; then echo "Expected a valid sign-in" >&2; exit 1; fi
        echo "Imported 1 credential"
        exit 0 ;;
      "auth export")
        [ -e "$data/unreadable" ] && exit 1
        [ -s "$data/imported" ] || { echo "[]"; exit 0; }
        tr ',' '\\n' < "$data/imported" | sed -n 's/.*"id":\\("[^"]*"\\).*/    "id": \\1,/p'
        exit 0 ;;
      "api --standalone")
        echo "$3 $4" >> "$HOME/removed"
        [ -e "$data/stuck" ] || : > "$data/imported"
        exit 0 ;;
    esac
    out="$JOSEPH_FILES_DIR"
    {
      echo "home=$HOME"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
      # Not echo, which in some shells turns \\n in a word into a new line.
      printf 'arguments:%s\\n' "$*"
      echo "imported=$(cat "$data/imported")"
      echo "data holds:$(ls -A "$data" | tr '\\n' ' ')"
      echo "hooks=$(env | grep -c core.hooksPath)"
      echo "rules=$(cat "$HOME/.config/opencode/AGENTS.md")"
      echo "config holds:$(ls -A "$HOME/.config/opencode" | sort | tr '\\n' ' ')"
      echo "skill=$(cat "$HOME/.config/opencode/skills/one/SKILL.md")"
      for path in #{Enum.map_join(reads, " ", &quoted/1)}; do
        cat "$path" >/dev/null 2>&1 && echo "read $path"
      done
      for path in #{Enum.map_join(writes, " ", &quoted/1)}; do
        ( echo x >> "$path" ) 2>/dev/null && echo "wrote $path"
      done
      echo "a note the task left" > "$HOME/note"
      echo "an invented conversation" > "$data/opencode.db"
    } > "$out/probe.part" 2>&1
    mv "$out/probe.part" "$out/probe"
    exec cat
    """
  end

  test "a sandboxed OpenCode imports the sign-in into a database of its own", context do
    %{session: session, home: home} = context
    stand_in(context.command, script(context))

    assert {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    assert {:ok, "ses_" <> _ = native_id} = OpenCode.start(session, "the brief", launch)
    lines = probe(session)

    assert line(lines, "home=") == home
    assert line(lines, "arguments:") =~ "--standalone --session #{native_id} --auto"

    # The sign-in is in the task's own database, and the variable that
    # carried it is gone before the agent starts.
    assert line(lines, "imported=") == @sign_in
    assert line(lines, "data holds:") == "imported "
    names = lines |> line("names:") |> String.split()
    assert "OPENCODE_CONFIG_CONTENT" in names
    refute "JOSEPH_OPENCODE_SIGN_IN" in names
    refute "XDG_RUNTIME_DIR" in names
    assert line(lines, "hooks=") == "0"

    # The user's rules and skills are there to read. Their settings,
    # database, plugins and secrets are not.
    assert line(lines, "rules=") == "invented rules"
    assert line(lines, "config holds:") == "AGENTS.md skills "
    assert line(lines, "skill=") == "an invented skill"
    refute Enum.any?(lines, &String.starts_with?(&1, ["read ", "wrote "]))

    # The sign-in is in no file the launch left, and not on the screen.
    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    assert {:ok, screen} = Joseph.Harness.Tmux.capture(session)
    refute screen =~ "sk-invented"
    refute screen =~ "gho_invented"
  end

  test "a resumed task has the sign-in the file holds now", context do
    %{session: session, auth_file: auth_file} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    {:ok, native_id} = OpenCode.start(session, "the brief", launch)
    assert line(probe(session), "imported=") == @sign_in
    session = %{session | native_session_id: native_id}

    stop = fn ->
      Joseph.Harness.Tmux.kill(session)
      File.rm(Path.join(Joseph.Files.dir(session.id), "probe"))
    end

    again = fn ->
      stop.()
      {:ok, launch} = Harness.launch_context(session, OpenCode, [])
      assert :ok = OpenCode.resume(session, "go on", launch)
    end

    # The same IDs with another key, as after the key was changed.
    changed = String.replace(@sign_in, "sk-invented", "sk-changed")
    File.write!(auth_file, changed)
    again.()
    assert line(probe(session), "imported=") == changed

    home = Sandbox.home(session.id)

    assert File.read!(Path.join(home, "removed")) == """
           DELETE /api/credential/cred_invented1
           DELETE /api/credential/cred_invented2
           """

    # When what is there cannot be listed, or stays, there is no agent: it
    # would go on with the old key.
    for name <- ~w(unreadable stuck) do
      file = Path.join(home, ".local/share/opencode/#{name}")
      File.write!(file, "")
      stop.()
      {:ok, launch} = Harness.launch_context(session, OpenCode, [])
      {result, _log} = with_log(fn -> OpenCode.resume(session, "go on", launch) end)
      assert result == {:error, {:sandbox, :opencode_import}}
      assert OpenCode.status(session) == :exited
      refute File.exists?(Path.join(Joseph.Files.dir(session.id), "probe"))
      File.rm!(file)
    end
  end

  test "a run in the home that would reach a sign-in is refused", context do
    %{session: session} = context
    stand_in(context.command, script(context))
    {:ok, _launch} = Harness.launch_context(session, OpenCode, [])
    assert {_output, 0} = Sandbox.run_in_home(session, "true", [], timeout: 20_000)

    # A sign-in's folder put in the task's home after the task was planned.
    login = Path.join(Sandbox.home(session.id), "a-sign-in")
    File.mkdir_p!(login)
    Application.put_env(:joseph, :claude_login_dir, login)
    on_exit(fn -> Application.delete_env(:joseph, :claude_login_dir) end)

    assert {:error, {:holds_sign_in, _path, :claude_login_dir}} =
             Sandbox.run_in_home(session, "true", [], timeout: 20_000)
  end

  test "reading a conversation after the clean-up makes nothing", context do
    %{session: session} = context
    stand_in(context.command, script(context))
    {:ok, _launch} = Harness.launch_context(session, OpenCode, [])
    session = %{session | native_session_id: OpenCode.native_id(session)}
    folder = Path.join(Joseph.Paths.get(:sandboxes), session.id)
    assert File.dir?(folder)

    :ok = Sandbox.remove(session.id)
    assert Transcript.export(session) == {:error, :missing}
    assert Sandbox.run_in_home(session, "true", []) == {:error, :missing}
    refute File.exists?(folder)
  end

  test "the first message is in the task's home, where the plugin can remove it", context do
    %{session: session, home: home} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    first = Path.join(Sandbox.home(session.id), ".joseph-first-message")

    # A link the task left there is replaced, and what it leads to is not
    # written to.
    elsewhere = Path.join(context.dir, "elsewhere")
    File.write!(elsewhere, "the user's own")
    File.ln_s!(elsewhere, first)

    assert {:ok, _id} = OpenCode.start(session, "the brief", launch)
    assert File.read!(first) =~ ~r/\Athe brief\n/
    assert File.lstat!(first).type == :regular
    assert File.read!(elsewhere) == "the user's own"
    refute File.exists?(Path.join(launch.runtime_dir, "first-message"))

    # The plugin is told where the file is as the agent sees it.
    [plugin] = Path.wildcard(Path.join(launch.runtime_dir, "**/index.js"))
    assert File.read!(plugin) =~ Jason.encode!(Path.join(home, ".joseph-first-message"))

    # Nothing is typed until the plugin has removed it, a link to nothing in
    # its place included.
    probe(session)
    assert OpenCode.send(session, "the next one") == {:hold, :first_message}
    File.rm!(first)
    File.ln_s!(Path.join(home, "none"), first)
    assert OpenCode.send(session, "the next one") == {:hold, :first_message}
    File.rm!(first)
    refute OpenCode.send(session, "the next one") == {:hold, :first_message}
    Joseph.Harness.Tmux.kill(session)

    # A folder in its place starts nothing.
    File.mkdir_p!(Path.join(first, "in the way"))

    assert OpenCode.start(session, "the brief", launch) ==
             {:error, {:sandbox, :home_changed}}
  end

  test "the first message is made outside the task's home and moved in", context do
    %{session: session} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    home = Sandbox.home(session.id)
    around = Path.dirname(home)
    before = File.ls!(home)

    # With the folder around the home closed there is nowhere to make the
    # file: the home, which a program of the task's can change at any time,
    # is not used for it.
    File.chmod!(around, 0o500)
    on_exit(fn -> File.chmod(around, 0o700) end)

    assert OpenCode.start(session, "the brief", launch) ==
             {:error, {:sandbox, :home_changed}}

    assert File.ls!(home) == before
    File.chmod!(around, 0o700)
  end

  test "reading a conversation makes nothing in the task's home", context do
    %{session: session} = context
    {:ok, _launch} = Harness.launch_context(session, OpenCode, [])
    session = %{session | native_session_id: OpenCode.native_id(session)}
    home = Sandbox.home(session.id)

    all = fn ->
      home |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.sort()
    end

    # As OpenCode does, it makes a database where it finds none, and has a
    # log, a state and settings, wherever it is told to keep them.
    stand_in(Path.join([Path.dirname(home), "tmp", "opencode-export"]), """
    #!/bin/sh
    for dir in "${XDG_DATA_HOME:-$HOME/.local/share}" "${XDG_STATE_HOME:-$HOME/.local/state}" \\
        "${XDG_CACHE_HOME:-$HOME/.cache}" "${XDG_CONFIG_HOME:-$HOME/.config}"; do
      mkdir -p "$dir/opencode/log" && echo x > "$dir/opencode/log/opencode.log" || exit 1
    done
    db="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}"
    [ -e "$db" ] || echo "an empty one" > "$db"
    printf '{"info":{},"messages":[{"type":"user","text":"%s"}]}' "$(cat "$db")"
    """)

    Application.put_env(:joseph, OpenCode, command: "/tmp/opencode-export")

    # A task that never got as far as a conversation.
    before = all.()
    assert Transcript.export(session) == {:error, :missing}
    assert all.() == before

    # Nor when a link stands where the database would be.
    data = Path.join(home, ".local/share/opencode")
    File.mkdir_p!(data)
    File.ln_s!("none", Path.join(data, "opencode.db"))
    before = all.()
    assert Transcript.export(session) == {:error, :missing}
    assert all.() == before

    File.rm!(Path.join(data, "opencode.db"))
    File.write!(Path.join(data, "opencode.db"), "an invented conversation")
    before = all.()
    assert {:ok, %{"messages" => [%{"text" => text}]}} = Transcript.export(session)
    assert text == "an invented conversation"
    assert all.() == before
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
    File.write!(auth_file, String.replace(@sign_in, "sk-invented", "refuse"))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    {result, log} = with_log(fn -> OpenCode.start(session, "the brief", launch) end)
    assert result == {:error, {:sandbox, :opencode_import}}
    refute log =~ "refuse"
    assert OpenCode.status(session) == :exited
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "probe"))
    assert Sandbox.explain(:opencode_import) =~ "JOSEPH_SANDBOX_OPENCODE_AUTH_FILE"
    assert Sandbox.explain(:opencode_import) =~ "Nothing was started."

    # Nothing of the launch is left, the sign-in and the brief least of all.
    for name <- ~w(launch.sh sandbox.args sandbox.agent),
        do: refute(File.exists?(Path.join(launch.runtime_dir, name)))

    refute File.exists?(first_message(session))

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

  test "an import that hangs is said to be one, and leaves nothing", context do
    %{session: session} = context
    stand_in(context.command, "#!/bin/sh\nexec sleep 60\n")
    tmux = Application.get_env(:joseph, Joseph.Harness.Tmux)
    on_exit(fn -> Application.put_env(:joseph, Joseph.Harness.Tmux, tmux) end)
    Application.put_env(:joseph, Joseph.Harness.Tmux, Keyword.put(tmux, :launch_wait, 2_000))
    Application.put_env(:joseph, OpenCode, command: context.command, sandbox_import_wait: 1_000)

    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    {result, log} = with_log(fn -> OpenCode.start(session, "the brief", launch) end)
    assert result == {:error, {:sandbox, :opencode_import_timeout}}
    assert log =~ "did not end in time"
    refute log =~ "Bubblewrap did not start"
    assert OpenCode.status(session) == :exited
    assert Sandbox.explain(:opencode_import_timeout) =~ "did not finish importing"
    assert Sandbox.explain(:opencode_import_timeout) =~ "Nothing was started."

    for name <- ~w(launch.sh sandbox.args sandbox.agent),
        do: refute(File.exists?(Path.join(launch.runtime_dir, name)))

    refute File.exists?(first_message(session))
  end

  test "the first message goes with a launch that is stopped, or cannot be written", context do
    %{session: session} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])

    # The stand-in has no plugin to take the message, so it is there until
    # the agent is stopped.
    assert {:ok, _native_id} = OpenCode.start(session, "the brief", launch)
    assert File.read!(first_message(session)) =~ "the brief"
    assert :ok = OpenCode.stop(session)
    refute File.exists?(first_message(session))

    # A stop that tmux does not carry out leaves the agent, which may still
    # be starting, and its message, which the server has taken to be
    # delivered. The stop that works takes it.
    assert {:ok, _native_id} = OpenCode.start(session, "the brief", launch)
    assert File.exists?(first_message(session))
    tmux = Application.get_env(:joseph, Joseph.Harness.Tmux)
    missing = Path.join(context.bin, "no-tmux-here")
    Application.put_env(:joseph, Joseph.Harness.Tmux, Keyword.put(tmux, :command, missing))
    assert {:error, _reason} = OpenCode.stop(session)
    Application.put_env(:joseph, Joseph.Harness.Tmux, tmux)
    assert OpenCode.status(session) == :running
    assert File.read!(first_message(session)) =~ "the brief"
    assert :ok = OpenCode.stop(session)
    refute File.exists?(first_message(session))

    # A folder where the launcher goes: the launch raises before it starts.
    launcher = Path.join(launch.runtime_dir, "launch.sh")
    File.mkdir_p!(Path.join(launcher, "in-the-way"))
    assert_raise File.Error, fn -> OpenCode.start(session, "the brief", launch) end
    refute File.exists?(first_message(session))
  end

  # Where the server puts the brief for the plugin, in the task's own home.
  defp first_message(session),
    do: Path.join(Sandbox.home(session.id), ".joseph-first-message")

  # The claim of a launch whose import hangs, as a server that stopped in the
  # middle of it leaves it.
  defp claim(id) do
    dir = Path.join(Joseph.Paths.get(:runtime), id)

    wait_for(fn ->
      with {:ok, "preparing\n"} <- File.read(Path.join(dir, "sandbox.inside")),
           [claim] <- Path.wildcard(Path.join(dir, "launch-*.ran")),
           do: claim,
           else: (_ -> nil)
    end)
  end

  defp hang(context) do
    # Only what belongs to the import hangs: the server also asks the
    # command for its models.
    stand_in(
      context.command,
      ~s(#!/bin/sh\n[ "$1" = auth ] && exec sleep 300\nexit 1\n)
    )

    tmux = Application.get_env(:joseph, Tmux)
    on_exit(fn -> Application.put_env(:joseph, Tmux, tmux) end)
    limits = [start_timeout: 10_000, launch_wait: 10_000]
    Application.put_env(:joseph, Tmux, Keyword.merge(tmux, limits))
    Application.put_env(:joseph, OpenCode, command: context.command, sandbox_import_wait: 60_000)
  end

  # The claim as it is `seconds_ago` seconds after it was written, by the
  # machine's boot clock and by the file's time, which go on together.
  defp written(claim, seconds_ago) do
    note = claim |> File.read!() |> Jason.decode!()
    [boot, then] = note["boot"]
    now = up() - seconds_ago * 1_000
    note = %{note | "boot" => [boot, now], "until" => note["until"] - then + now}
    File.write!(claim, Jason.encode!(note))
    File.touch!(claim, System.os_time(:second) - seconds_ago)
  end

  defp up do
    [seconds | _] = "/proc/uptime" |> File.read!() |> String.split()
    round(String.to_float(seconds) * 1_000)
  end

  @tag :capture_log
  test "a launch that comes to its agent after its time, with nobody to end it, starts none",
       context do
    %{session: session} = context
    gate = Path.join(Sandbox.home(session.id), "gate")

    # The import waits for the test, and then ends well.
    stand_in(context.command, """
    #!/bin/sh
    case "$1 $2" in
      "auth export") echo "[]"; exit 0 ;;
      "auth import") while [ ! -e "$HOME/gate" ]; do sleep 0.05; done; echo "Imported 1 credential"; exit 0 ;;
    esac
    exec cat
    """)

    tmux = Application.get_env(:joseph, Tmux)
    on_exit(fn -> Application.put_env(:joseph, Tmux, tmux) end)

    Application.put_env(
      :joseph,
      Tmux,
      Keyword.merge(tmux, start_timeout: 1_000, launch_wait: 1_000)
    )

    Application.put_env(:joseph, OpenCode, command: context.command, sandbox_import_wait: 1_000)
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])

    # The server stops in the middle of the start, and its time, 4 s from
    # when the launch was written, runs out before the import ends.
    {:ok, starting} = Task.start(fn -> OpenCode.start(session, "the brief", launch) end)
    claim(session.id)
    Process.exit(starting, :kill)
    Process.sleep(5_000)

    # A server started since, with more time for a start, does not give the
    # launch that time.
    Application.put_env(:joseph, Tmux, Keyword.merge(tmux, start_timeout: 60_000))
    File.write!(gate, "")
    inside = Path.join(launch.runtime_dir, "sandbox.inside")
    assert wait_for(fn -> Tmux.presence(session) == :gone or File.read!(inside) =~ "inside" end)
    Process.sleep(200)

    # The launch itself saw that its time was up, and ended.
    refute File.read!(inside) =~ "inside"
    status = File.read!(Path.join(launch.runtime_dir, "sandbox.status"))
    assert status =~ ~r/"exit-code"\s*:\s*72\b/
    assert OpenCode.status(session) == :exited
    assert OpenCode.last_launch(session) == :none
    refute File.exists?(first_message(session))
  end

  @tag :capture_log
  test "after a restart an import that hangs has the time it had, and no more", context do
    %{session: session} = context
    hang(context)
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])

    # The server stops in the middle of the start.
    {:ok, starting} = Task.start(fn -> OpenCode.start(session, "the brief", launch) end)
    claim = claim(session.id)
    Process.exit(starting, :kill)

    assert OpenCode.last_launch(session) == {:error, :sandbox_not_entered}
    # The wall clock put forward, as after a boot with a bad clock, takes
    # none of the time: it is counted by the boot clock.
    File.touch!(claim, System.os_time(:second) - 1_000)
    assert OpenCode.last_launch(session) == {:error, :sandbox_not_entered}
    # Three waits of 10 s and the import's 60 s.
    written(claim, 80)
    assert OpenCode.last_launch(session) == {:error, :sandbox_not_entered}
    assert OpenCode.status(session) == :running
    assert File.exists?(first_message(session))

    written(claim, 100)
    assert OpenCode.last_launch(session) == {:error, {:sandbox, :opencode_import_timeout}}
    assert OpenCode.status(session) == :exited

    for name <- ~w(launch.sh sandbox.args sandbox.agent),
        do: refute(File.exists?(Path.join(launch.runtime_dir, name)))

    refute File.exists?(first_message(session))
    # It is told once. Another start may be made after it.
    assert OpenCode.last_launch(session) == :none
  end

  test "a task whose import hangs over a restart of the server fails, and says why", context do
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "opencode", OpenCode))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
    stop_sessions_on_exit()
    write_policy("sandbox:\n  default: on\n  folders:\n    all:\n      - #{context.bin}\n")
    hang(context)
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    # The call is answered once the agent has started, which it never does.
    starting =
      Task.async(fn ->
        capture_log(fn ->
          Joseph.Tasks.start_task(joseph, %{
            brief: "the brief",
            harness: "opencode",
            workspace: %{type: "scratch"}
          })
        end)
      end)

    task =
      wait_for(fn -> Joseph.Repo.get_by(Sessions.Session, kind: "worker", status: "starting") end)

    on_exit(fn -> Tmux.kill(task) end)
    claim = claim(task.id)
    server = GenServer.whereis(Sessions.Server.via(task.id))
    ref = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, :process, ^server, :killed}

    Task.await(starting, 30_000)

    # The server that comes back waits for as long as the first would have.
    server =
      wait_for(fn ->
        pid = GenServer.whereis(Sessions.Server.via(task.id))
        if pid != server, do: pid
      end)

    capture_log(fn ->
      send(server, :check_agent)
      :sys.get_state(server)
      assert Sessions.get_session(task.id).status == "starting"

      written(claim, 100)
      send(server, :check_agent)
      :sys.get_state(server)
    end)

    assert Sessions.get_session(task.id).status == "failed"

    assert [%{payload: %{"reason" => reason}}] =
             Enum.filter(Sessions.list_events(task.id), &(&1.type == "harness_error"))

    assert reason == Sandbox.explain(:opencode_import_timeout)
    assert Tmux.presence(task) == :gone
    refute File.exists?(first_message(task))
  end

  test "a task whose sign-in was refused has not started, and says why", context do
    %{auth_file: auth_file, bin: bin} = context
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "opencode", OpenCode))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
    stop_sessions_on_exit()
    write_policy("sandbox:\n  default: on\n  folders:\n    all:\n      - #{bin}\n")
    stand_in(context.command, script(context))
    File.write!(auth_file, String.replace(@sign_in, "sk-invented", "refuse"))
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    capture_log(fn ->
      {:ok, task} =
        Joseph.Tasks.start_task(joseph, %{
          brief: "the brief",
          harness: "opencode",
          workspace: %{type: "scratch"}
        })

      send(self(), {:task, task})
      assert wait_for(fn -> Sessions.get_session(task.id).status == "failed" end)
    end)

    assert_received {:task, task}
    on_exit(fn -> Joseph.Harness.Tmux.kill(task) end)
    session = Sessions.get_session(task.id)
    assert session.sandbox

    # With no conversation recorded, another start is a first start and not
    # a resume of what was never there.
    assert session.native_session_id == nil
    events = Sessions.list_events(task.id)
    refute Enum.any?(events, &(&1.type == "harness_started"))

    assert [%{payload: %{"reason" => reason}}] =
             Enum.filter(events, &(&1.type == "harness_error"))

    assert reason == Sandbox.explain(:opencode_import)
  end

  test "a sign-in that OpenCode could not import starts nothing", context do
    %{session: session, auth_file: auth_file} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])
    [key, copilot] = Jason.decode!(@sign_in)

    refused =
      for(name <- ~w(id label active), do: [Map.delete(key, name)]) ++
        for(id <- ["", nil, 1, "../session", "a b"], do: [%{key | "id" => id}]) ++
        [
          [%{key | "label" => nil}],
          [%{key | "active" => "yes"}],
          [%{key | "value" => %{"type" => "key"}}],
          [%{key | "value" => %{"type" => "key", "key" => ""}}],
          # Of two with one ID, OpenCode would pass over the second.
          [key, %{key | "label" => "another"}]
        ]

    refused =
      for(list <- refused, do: {list, Enum.map(list, fn _ -> "invented" end)}) ++
        for name <- ~w(methodID refresh access) do
          {[key, update_in(copilot["value"], &Map.delete(&1, name))], ["github-copilot"]}
        end

    for {list, providers} <- refused do
      File.write!(auth_file, Jason.encode!(list))
      reason = {:opencode_login_unusable, providers}
      assert OpenCode.sandbox_needs() == {:error, reason}
      assert OpenCode.start(session, "the brief", launch) == {:error, {:sandbox, reason}}
      assert Harness.launch_context(session, OpenCode, []) == {:error, {:sandbox, reason}}
    end

    text = Sandbox.explain({:opencode_login_unusable, ["invented", "invented"]})
    assert text =~ "(invented)"
    assert text =~ "Export it again"
    assert text =~ "Nothing was started."
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "probe"))
  end

  test "a sign-in that is renewed by replacing it starts nothing", context do
    %{session: session, auth_file: auth_file} = context
    stand_in(context.command, script(context))
    {:ok, launch} = Harness.launch_context(session, OpenCode, [])

    key = %{"integrationID" => "invented", "value" => %{"type" => "key", "key" => "sk-invented"}}

    account = fn provider, value ->
      %{"integrationID" => provider, "value" => Map.merge(%{"type" => "oauth"}, value)}
    end

    renewed = %{"refresh" => "rt-invented", "access" => "at-invented", "expires" => 1_800_000_000}

    refused = [
      # An account sign-in with a refresh token, alone or beside a key.
      {[account.("openai", renewed)], ["openai"]},
      {[key, account.("opencode", renewed), account.("gitlab", renewed)], ["opencode", "gitlab"]},
      # GitHub Copilot's is taken only as the token that is never renewed.
      {[account.("github-copilot", renewed)], ["github-copilot"]},
      # A sign-in that points at one outside the sandbox, and one of no kind.
      {[%{"integrationID" => "anthropic", "value" => %{"type" => "external"}}], ["anthropic"]},
      {[%{"integrationID" => "invented", "value" => %{"key" => "sk-invented"}}], ["invented"]},
      # A name that is not a plain one is not repeated to the user.
      {[account.("an invented\nname", renewed)], ["one with no plain name"]},
      {["not a sign-in"], ["one with no plain name"]}
    ]

    for {list, providers} <- refused do
      File.write!(auth_file, Jason.encode!(list))
      reason = {:opencode_login_kind, providers}
      assert OpenCode.sandbox_needs() == {:error, reason}
      assert OpenCode.start(session, "the brief", launch) == {:error, {:sandbox, reason}}
      assert Harness.launch_context(session, OpenCode, []) == {:error, {:sandbox, reason}}
    end

    text = Sandbox.explain({:opencode_login_kind, ["openai", "openai", "gitlab"]})
    assert text =~ "(openai, gitlab)"
    assert text =~ "Export only API keys and GitHub Copilot's sign-in"
    assert text =~ "JOSEPH_SANDBOX_OPENCODE_AUTH_FILE"
    assert text =~ "Nothing was started."
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "probe"))
  end
end
