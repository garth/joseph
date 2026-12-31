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
  # database, and refuses a sign-in that says so. As the agent it reports.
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
    File.write!(auth_file, ~s([{"integrationID":"refuse","value":{"type":"key","key":"x"}}]))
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
