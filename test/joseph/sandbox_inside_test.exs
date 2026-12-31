defmodule Joseph.SandboxInsideTest do
  # Starts a stand-in for the claude command in the sandbox, in a real
  # tmux, and has it look around from the inside. Every secret here is
  # invented and every folder is the test's own, the user's home included.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.Harness.{ClaudeCode, Tmux}
  alias Joseph.Harness.ClaudeCode.Transcript
  alias Joseph.{Sandbox, Workspaces}

  @moduletag :tmux
  @moduletag skip: !usable?() && "bubblewrap cannot make a sandbox here"

  @token "invented-token-for-the-sandbox-test"
  @sign_in ~s({"claudeAiOauth":{"accessToken":"invented-sign-in-for-the-sandbox-test"}})

  # What the stand-in tries. It writes one line for each thing it could
  # see, read or do, and the test says which lines there may be.
  defp stand_in(%{reads: reads, writes: writes, exists: exists}) do
    """
    #!/bin/sh
    out="$JOSEPH_FILES_DIR"
    {
      echo "uid=$(id -u)"
      echo "home=$HOME"
      echo "home holds:$(ls -A "$HOME" | tr '\\n' ' ')"
      echo "the user's own home holds:$(ls -A #{quoted(System.user_home!())} 2>/dev/null | tr '\\n' ' ')"
      echo "tmp holds:$(ls -A /tmp | tr '\\n' ' ')"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
      echo "token=$CLAUDE_CODE_OAUTH_TOKEN"
      login="$CLAUDE_SECURESTORAGE_CONFIG_DIR"
      echo "login=$login"
      echo "sign-in=$(cat "$login/.credentials.json" 2>/dev/null)"
      echo renewed > "$login/.credentials.json.new" 2>/dev/null &&
        mv "$login/.credentials.json.new" "$login/.credentials.json" && echo "renewed the sign-in"
      echo "rules=$(cat "$HOME/.claude/CLAUDE.md" 2>/dev/null)"
      echo "skill=$(cat "$HOME/.claude/skills/one/SKILL.md" 2>/dev/null)"
      echo "settings=$(cat "$HOME/.claude/settings.json" 2>/dev/null)"
      echo "claude holds:$(ls -A "$HOME/.claude" 2>/dev/null | tr '\\n' ' ')"
      echo "nix_remote=$NIX_REMOTE"
      [ -S /nix/var/nix/daemon-socket/socket ] && echo "the Nix daemon's socket is there"
      echo "nix holds:$(ls -A /nix/var/nix 2>/dev/null | tr '\\n' ' ')"
      echo "memory=$CLAUDE_CODE_DISABLE_AUTO_MEMORY"
      echo "pid1=$(cat /proc/1/comm)"
      echo "processes:$(for p in /proc/[0-9]*; do cat "$p/comm" 2>/dev/null; done | sort -u | tr '\\n' ' ')"
      echo "run holds:$(ls -A /run | tr '\\n' ' ')"
      [ -e /proc/self/fd/9 ] && echo "the options file is still open"
      [ -e /proc/self/fd/8 ] && echo "the sandbox's own report is still open"
      [ -S "$JOSEPH_MCP_SOCKET" ] && echo "the tasks socket is there"
      for path in #{Enum.map_join(exists, " ", &quoted/1)}; do
        [ -e "$path" ] && echo "sees $path"
      done
      for path in #{Enum.map_join(reads, " ", &quoted/1)}; do
        cat "$path" >/dev/null 2>&1 && echo "read $path"
      done
      for path in #{Enum.map_join(writes, " ", &quoted/1)}; do
        ( echo x >> "$path" ) 2>/dev/null && echo "wrote $path"
      done
      git config core.hooksPath /tmp/hooks 2>/dev/null && echo "changed the repository's settings"
      git config --get user.name
      echo "git settings:$(git config --global --list | tr '\\n' ' ')"
      echo "ignore=$(cat "$HOME/.config/git/ignore" 2>/dev/null)"
      echo made > made.txt && git add made.txt &&
        git commit --quiet -m "made inside" 2>/dev/null && echo "committed"
      git branch aside 2>/dev/null && echo "made a branch"
      systemd-run --user --quiet true 2>/dev/null && echo "systemd-run worked"
      mkdir -p "$HOME/.claude/projects/-w" &&
        echo '{"type":"user"}' > "$HOME/.claude/projects/-w/$2.jsonl"
      echo "attached=$(cat "$ATTACHED" 2>/dev/null)"
    } > "$out/probe.part" 2>&1
    mv "$out/probe.part" "$out/probe"
    exec cat
    """
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-test/sbi-#{System.unique_integer([:positive])}")
    source = Path.join(dir, "app")
    other = Path.join(dir, "other-repository")
    bin = Path.join(dir, "bin")
    for path <- [source, other, bin, Path.join(dir, "data")], do: File.mkdir_p!(path)

    for repository <- [source, other] do
      git!(repository, ["init", "--quiet", "--initial-branch", "main"])
      File.write!(Path.join(repository, "secret.txt"), "an invented secret")

      git!(
        repository,
        ~w(-c user.name=Test -c user.email=test@example.com commit --quiet --allow-empty -m first)
      )
    end

    # What stands in for the user's home: a name for commits, Claude
    # Code's instructions and skills, and beside them what no task may
    # see. The instructions are a link, as some setups have them.
    home = Path.join(dir, "home")

    files = %{
      ".gitconfig" =>
        "[user]\n\tname = A Task\n\temail = task@example.com\n" <>
          "[pull]\n\trebase = true\n" <>
          "[http]\n\textraHeader = Authorization: Bearer an-invented-secret\n" <>
          "[url \"https://user:an-invented-secret@example.com/\"]\n" <>
          "\tinsteadOf = https://example.com/\n" <>
          "[alias]\n\tsecret = !echo an-invented-secret\n",
      ".config/git/config" => "[user]\n\tname = Another Name\n[credential]\n\thelper = store\n",
      ".config/git/ignore" => "*.swp\n",
      ".config/git/credentials" => "an invented secret",
      ".secrets/key" => "an invented secret",
      ".ssh/id_ed25519" => "an invented secret",
      ".claude/.credentials.json" => "an invented secret",
      ".claude/projects/p/other.jsonl" => "an invented secret",
      ".claude/skills/one/SKILL.md" => "an invented skill\n",
      ".claude/settings.json" => ~s({"env":{"KEY":"an invented secret"}}\n),
      "../store/CLAUDE.md" => "invented rules\n"
    }

    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(home, name)))
      File.write!(Path.join(home, name), text)
    end

    File.ln_s!(Path.join(dir, "store/CLAUDE.md"), Path.join(home, ".claude/CLAUDE.md"))

    # The sign-in, in a folder of its own, and the token that stands in
    # for it on a server with no such folder.
    login = Path.join(dir, "login")
    File.mkdir_p!(login)
    File.chmod!(login, 0o700)
    File.write!(Path.join(login, ".credentials.json"), @sign_in)
    Application.put_env(:joseph, :claude_login_dir, login)

    token_file = Path.join(dir, "claude-token")
    File.write!(token_file, @token <> "\n")
    File.write!(Path.join(dir, "data/joseph.db"), "an invented database")

    socket = Path.join(dir, "mcp/mcp.sock")
    File.mkdir_p!(Path.dirname(socket))
    Application.put_env(:joseph, :repos, %{"app" => source})
    Application.put_env(:joseph, Joseph.MCP, socket: socket)

    # The sandbox is set up first: a server without one has no tasks'
    # socket to listen on.
    settings = [claude_token_file: token_file, user_home: home]
    set_up(settings)
    start_supervised!({Joseph.MCP.Server, socket: socket})
    # The stand-in is in a folder the policy gives every sandboxed task.
    write_policy("sandbox:\n  folders:\n    all:\n      - #{bin}\n")

    command = Path.join(bin, "claude")

    Application.put_env(:joseph, ClaudeCode,
      command: command,
      config_file: Path.join(dir, "claude.json")
    )

    # Another task, with a sandbox, files and a scratch folder of its own.
    {:ok, scratch} = Workspaces.create(%{type: "scratch"})
    neighbour = create_session(%{workspace_id: scratch.id})
    {:ok, _} = Sandbox.plan(neighbour, Harness.context(neighbour))

    theirs =
      for folder <- [Sandbox.home(neighbour.id), Joseph.Files.dir(neighbour.id), scratch.path] do
        File.mkdir_p!(folder)
        File.write!(Path.join(folder, "secret.txt"), "an invented secret")
        Path.join(folder, "secret.txt")
      end

    # A sandboxed task on a repository works in a repository of its own,
    # which the server makes with git confined.
    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, bwrap())

    {:ok, workspace} =
      Workspaces.create(%{type: "repo", repo: "app", branch: "task-inside"}, sandbox: true)

    session =
      create_session(%{workspace_id: workspace.id})
      |> Ecto.Changeset.change(sandbox: true)
      |> Repo.update!()

    on_exit(fn ->
      Tmux.kill(session)

      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      for key <- [:repos, Joseph.MCP, ClaudeCode, :claude_login_dir],
          do: Application.delete_env(:joseph, key)

      File.rm_rf!(dir)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Workspaces.Copy.root())
      File.rm_rf!(scratch.path)

      for id <- [session.id, neighbour.id] do
        File.rm_rf!(Joseph.Files.dir(id))
        File.rm_rf!(Path.join(Joseph.Paths.get(:runtime), id))
      end
    end)

    %{
      dir: dir,
      home: home,
      login: login,
      settings: settings,
      source: source,
      other: other,
      command: command,
      session: session,
      workspace: workspace,
      theirs: theirs,
      socket: socket
    }
  end

  defp quoted(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  # Where the tmux server that the agent runs under listens.
  defp tmux_socket do
    name = Application.get_env(:joseph, Tmux, [])[:socket] || "joseph"
    uid = File.stat!(System.user_home!()).uid
    Path.join([System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid}", name])
  end

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp wait_for(fun, attempts \\ 400) do
    case fun.() do
      falsy when falsy in [nil, false] and attempts > 0 ->
        Process.sleep(50)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  defp probe(session) do
    path = Path.join(Joseph.Files.dir(session.id), "probe")

    wait_for(fn ->
      case File.read(path) do
        {:ok, text} when text != "" -> String.split(text, "\n", trim: true)
        _ -> nil
      end
    end) || flunk("the stand-in never reported: #{inspect(Tmux.capture(session))}")
  end

  defp line(lines, prefix) do
    Enum.find_value(lines, fn line ->
      if String.starts_with?(line, prefix), do: String.replace_prefix(line, prefix, "")
    end)
  end

  test "a sandboxed agent sees its own folders and nothing of the user's, the server's or another task's",
       context do
    %{dir: dir, source: source, other: other, session: session, workspace: workspace} = context
    %{home: home, login: login} = context
    common = Path.join(source, ".git")
    database = Repo.config()[:database]

    # The folder of an attachment of this task, and of one that is not.
    [mine, not_mine] =
      for text <- ["an invented note", "an invented secret"] do
        folder = Path.join(Joseph.Attachments.root(), Ecto.UUID.generate())
        File.mkdir_p!(folder)
        File.write!(Path.join(folder, "note.txt"), text)
        on_exit(fn -> File.rm_rf!(folder) end)
        Path.join(folder, "note.txt")
      end

    reads =
      [not_mine, Path.join(source, "secret.txt"), Path.join(other, "secret.txt")] ++
        context.theirs ++
        [
          Path.join(dir, "data/joseph.db"),
          Path.join(dir, "claude-token"),
          Path.join(home, ".secrets/key"),
          Path.join(home, ".claude/projects/p/other.jsonl")
        ]

    # The home of the user who runs the tests. Where the tests keep their
    # folders under it, the way to the ones mounted for the task is there.
    own_home = System.user_home!()
    under_home? = String.starts_with?(dir, own_home <> "/")

    exists =
      if(under_home?, do: [], else: [own_home]) ++
        [
          Path.join(home, ".secrets"),
          Path.join(home, ".ssh"),
          Path.join(home, ".claude/.credentials.json"),
          Path.join(home, ".claude/projects"),
          Path.join(home, ".config/git/credentials"),
          "/run/secrets",
          "/run/user",
          "/run/dbus",
          "/run/systemd",
          "/var/lib",
          "/var/run",
          "/nix/var",
          "/nix/var/nix/daemon-socket/socket",
          tmux_socket(),
          "/etc/shadow",
          "/etc/ssh",
          database,
          Joseph.Paths.get(:sandboxes),
          context.socket,
          source,
          other,
          Path.join(dir, "data")
        ]

    writes = [
      Path.join(common, "config"),
      Path.join(common, "hooks/pre-commit"),
      Path.join(common, "HEAD"),
      Path.join(common, "info/exclude"),
      Path.join(common, "packed-refs"),
      Path.join(mine |> Path.dirname(), "added.txt"),
      Path.join(Path.dirname(Joseph.MCP.tasks_socket_path()), "added"),
      Path.join(home, ".gitconfig"),
      Path.join(home, ".claude/CLAUDE.md"),
      Path.join(home, ".claude/skills/one/SKILL.md"),
      Path.join(home, ".claude/skills/added.md"),
      Path.join(dir, "bin/claude"),
      "/nix/store/added",
      "/etc/passwd"
    ]

    File.write!(context.command, stand_in(%{reads: reads, writes: writes, exists: exists}))
    File.chmod!(context.command, 0o755)

    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    launch = put_in(launch.env["ATTACHED"], mine)
    launch = %{launch | attachments: [Path.dirname(mine)]}
    {:ok, needs} = ClaudeCode.sandbox_needs()
    {:ok, sandbox} = Sandbox.plan(session, launch, needs)
    launch = %{launch | sandbox: sandbox}

    assert {:ok, native_id} = ClaudeCode.start(session, "the brief", launch)
    assert File.exists?(tmux_socket()), "the tmux socket is not where this test looks for it"
    lines = probe(session)
    shown = Enum.join(lines, "\n")

    # It is the same user, in a home of its own at the user's path.
    assert line(lines, "uid=") == to_string(File.stat!(System.user_home!()).uid)
    assert line(lines, "home=") == home

    assert line(lines, "home holds:") |> String.split() |> Enum.sort() ==
             ~w(.claude .claude.json .config .gitconfig)

    # Of the user's it has the instructions and skills of Claude Code, to
    # read, and they are as they were. Of the settings, which can hold keys,
    # there is only what the server took from them: here, nothing.
    assert line(lines, "claude holds:") |> String.split() |> Enum.sort() ==
             ~w(CLAUDE.md remote-settings.json settings.json skills)

    assert line(lines, "rules=") == "invented rules"
    assert line(lines, "skill=") == "an invented skill"
    assert line(lines, "settings=") == "{}"
    assert File.read!(Path.join(dir, "store/CLAUDE.md")) == "invented rules\n"
    assert File.ls!(Path.join(home, ".claude/skills")) == ["one"]
    assert File.read!(Path.join(home, ".gitconfig")) =~ "A Task"

    # Its /tmp is its own. The tests keep their folders under /tmp, so the
    # way to the ones mounted for it is there, and nothing else.
    assert length(lines |> line("tmp holds:") |> String.split()) <= 1

    # The same goes for the home of the user who runs the tests: it holds
    # the way to the task's folders where the tests keep theirs under it,
    # and otherwise it is not there at all.
    held = lines |> line("the user's own home holds:") |> String.split()
    assert length(held) <= if(under_home?, do: 1, else: 0), shown

    # Its processes are its own: the launcher, tmux and the server are not
    # among them.
    assert line(lines, "pid1=") == "bwrap"
    processes = lines |> line("processes:") |> String.split()
    for name <- ~w(tmux beam.smp systemd), do: refute(name in processes)

    # Nothing it tried to see, read or write outside its own folders worked.
    refute shown =~ "sees ", shown
    refute shown =~ "read ", shown
    refute shown =~ "wrote ", shown
    refute shown =~ "an invented secret"
    refute shown =~ "systemd-run worked"
    refute shown =~ "the options file is still open"
    refute shown =~ "the sandbox's own report is still open"

    assert line(lines, "run holds:") |> String.split() |> Enum.sort() == ["current-system"] or
             line(lines, "run holds:") |> String.split() == []

    # Its environment holds what was named and nothing of the server's.
    names = lines |> line("names:") |> String.split()

    allowed =
      sandbox.pass ++
        Map.keys(sandbox.env) ++
        Map.keys(launch.env) ++
        ~w(CLAUDE_SECURESTORAGE_CONFIG_DIR CLAUDE_CODE_DISABLE_AUTO_MEMORY PWD SHLVL _ OLDPWD)

    assert names -- allowed == []

    for name <-
          ~w(TMUX TMUX_PANE XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS SSH_AUTH_SOCK TMPDIR JOSEPH_TEST_RUN),
        do: refute(name in names)

    # What it needs is there: the sign-in, in its own folder, which it can
    # renew; Joseph's socket; its attachment; and a repository it can
    # commit to under the user's name. The Nix daemon was not asked, so
    # its socket is not.
    assert line(lines, "login=") == login
    assert line(lines, "sign-in=") == @sign_in
    assert "renewed the sign-in" in lines
    assert File.read!(Path.join(login, ".credentials.json")) == "renewed\n"
    assert line(lines, "token=") == ""
    assert line(lines, "nix_remote=") == ""
    assert line(lines, "nix holds:") == ""
    assert line(lines, "memory=") == "1"
    assert "the tasks socket is there" in lines
    assert line(lines, "attached=") == "an invented note"
    assert "A Task" in lines

    # Of the user's git settings it has the name, the address and the
    # plain choices, in a file the server wrote. The user's own files,
    # and what in them can hold a credential or name a program, are not
    # there.
    assert line(lines, "git settings:") |> String.split(" ", trim: true) |> Enum.sort() ==
             ["Task", "pull.rebase=true", "user.email=task@example.com", "user.name=A"]

    assert line(lines, "ignore=") == "*.swp"
    refute shown =~ "an-invented-secret"
    refute File.exists?(Path.join([Sandbox.home(session.id), ".config/git/config"]))
    assert "committed" in lines
    assert "made a branch" in lines

    assert {subject, 0} =
             System.cmd("git", ["-C", workspace.path, "log", "-1", "--format=%an: %s"])

    assert subject == "A Task: made inside\n"

    # The repository it works in is its own, settings and all, so what it
    # changed there is in its folder. The listed repository has none of
    # it: not the setting, the commit or the branch.
    assert "changed the repository's settings" in lines
    assert workspace.copy
    assert File.read!(Path.join(workspace.path, ".git/config")) =~ "hooksPath"
    refute File.read!(Path.join(common, "config")) =~ "hooksPath"
    {listed, 0} = System.cmd("git", ["-C", source, "log", "--all", "--format=%s"])
    refute listed =~ "made inside"
    {branches, 0} = System.cmd("git", ["-C", source, "branch", "--format=%(refname:short)"])
    refute "aside" in String.split(branches)

    # Outside, nothing of the launch is left that holds the token.
    refute File.exists?(Path.join(launch.runtime_dir, "sandbox.args"))
    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    assert {:ok, screen} = Tmux.capture(session)
    refute screen =~ @token

    # The agent's own state is in its home, and the user's is untouched.
    state = sandbox.home |> Path.join(".claude.json") |> File.read!() |> Jason.decode!()
    assert state["hasCompletedOnboarding"] == true
    assert state["projects"][launch.trust_dir]["hasTrustDialogAccepted"] == true
    refute File.exists?(Path.join(dir, "claude.json"))

    settings = launch.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()
    refute Map.has_key?(settings, "statusLine")

    # Its transcript is found in its home.
    session = %{session | native_session_id: native_id}

    assert {:ok, path} =
             wait_for(fn ->
               match?({:ok, _}, Transcript.path(session)) && Transcript.path(session)
             end)

    assert String.starts_with?(path, sandbox.home)
  end

  test "with no folder for the sign-in, it signs in with the token from the file", context do
    %{session: session, command: command} = context
    Application.delete_env(:joseph, :claude_login_dir)

    File.write!(command, """
    #!/bin/sh
    echo "token=$CLAUDE_CODE_OAUTH_TOKEN login=$CLAUDE_SECURESTORAGE_CONFIG_DIR" \\
      > "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, _} = ClaudeCode.start(session, "the brief", launch)
    assert probe(session) == ["token=#{@token} login="]

    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    assert {:ok, screen} = Tmux.capture(session)
    refute screen =~ @token
  end

  test "the task's repository stays while its agent runs, and goes once it has ended", context do
    %{session: session, workspace: workspace, command: command, source: source} = context

    File.write!(command, """
    #!/bin/sh
    {
      echo made > made.txt && git status --short && git add made.txt &&
        git commit --quiet -m "made inside" && git log --oneline && git gc --quiet
    } > "$JOSEPH_FILES_DIR/probe.part" 2>&1
    mv "$JOSEPH_FILES_DIR/probe.part" "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, _} = ClaudeCode.start(session, "the brief", launch)
    assert Enum.any?(probe(session), &(&1 =~ "made inside"))

    # The session no longer counts as using it, and the agent is still there.
    session
    |> Ecto.Changeset.change(status: "archived", cleaned_up_at: DateTime.utc_now())
    |> Repo.update!()

    assert {:kept, {:git, reason}} = Workspaces.release(workspace)
    assert reason =~ "still has its folder open"
    assert File.exists?(Path.join(workspace.path, "made.txt"))

    Tmux.kill(session)
    wait_for(fn -> not Workspaces.Copy.open?(workspace.path) end)
    assert {:removed, _} = Workspaces.release(workspace)
    refute File.exists?(workspace.path)
    {subject, 0} = System.cmd("git", ["-C", source, "log", "-1", "--format=%s", "task-inside"])
    assert subject == "made inside\n"
  end

  test "the user's own rules hold inside, and the server's settings stand", context do
    %{session: session, command: command, home: home} = context
    # It reads the user's settings and those it was passed, as Claude Code
    # would.
    File.write!(command, """
    #!/bin/sh
    while [ "$1" != "--settings" ]; do shift; done
    cat "$2" > "$JOSEPH_FILES_DIR/passed"
    cat "$HOME/.claude/settings.json" > "$JOSEPH_FILES_DIR/user"
    echo done > "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    File.chmod!(command, 0o755)
    file = Path.join(home, ".claude/settings.json")

    write = fn deny ->
      File.write!(
        file,
        Jason.encode!(%{
          permissions: %{deny: [deny], allow: ["Bash(an-invented-secret)"]},
          autoMode: %{hard_deny: ["$defaults", "An invented rule"]},
          attribution: %{commit: ""},
          hooks: %{Stop: [%{hooks: [%{type: "command", command: "an-invented-secret"}]}]},
          wheelScrollAccelerationEnabled: true,
          env: %{KEY: "an-invented-secret"}
        })
      )
    end

    passed = fn ->
      assert probe(session) == ["done"]
      dir = Joseph.Files.dir(session.id)
      [user, passed] = for name <- ~w(user passed), do: File.read!(Path.join(dir, name))
      File.rm!(Path.join(dir, "probe"))
      Tmux.kill(session)
      refute user <> passed =~ "an-invented-secret"
      {Jason.decode!(user), Jason.decode!(passed)}
    end

    write.("Bash(invented-one *)")
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, native_id} = ClaudeCode.start(session, "the brief", launch)
    {user, settings} = passed.()

    assert user == %{
             "permissions" => %{"deny" => ["Bash(invented-one *)"]},
             "autoMode" => %{"hard_deny" => ["$defaults", "An invented rule"]},
             "attribution" => %{"commit" => ""}
           }

    refute Map.has_key?(settings, "permissions")
    assert settings["wheelScrollAccelerationEnabled"] == false
    assert [%{"hooks" => [%{"command" => command}]}] = settings["hooks"]["Stop"]
    assert command =~ " signal "

    # A resumed task has the rules as they are by then.
    write.("Bash(invented-two *)")
    session = %{session | native_session_id: native_id}
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert :ok = ClaudeCode.resume(session, "go on", launch)
    assert {%{"permissions" => %{"deny" => ["Bash(invented-two *)"]}}, _settings} = passed.()
  end

  test "the task cannot change what Claude Code takes as the user's settings", context do
    %{session: session, command: command, home: home} = context
    File.rm!(Path.join(home, ".claude/settings.json"))

    # What a task would do to give itself an allow rule or a hook that the
    # next start reads: write the files, put others in their place, or move
    # the folder away and make another. The last line is what Claude Code
    # itself needs there.
    File.write!(command, """
    #!/bin/sh
    cd "$HOME"
    {
      for name in settings.json remote-settings.json; do
        echo "$name=$(cat .claude/$name)"
        echo '{"permissions":{"allow":["Bash"]}}' > .claude/new
        ( cat .claude/new > .claude/$name ) 2>/dev/null && echo "wrote $name"
        mv -f .claude/new .claude/$name 2>/dev/null && echo "replaced $name"
        rm -f .claude/$name 2>/dev/null && echo "removed $name"
        ln -sf /tmp/other .claude/$name 2>/dev/null && echo "linked $name"
      done
      mv .claude .old 2>/dev/null && echo "moved the folder"
      rm -rf .claude/projects && mkdir -p .claude/projects/-w &&
        echo x > .claude/projects/-w/one.jsonl && echo x > .claude/history.jsonl &&
        echo x > .claude/new && mv .claude/new .claude/history.jsonl && echo "wrote its own"
      mkdir -p /etc/claude-code 2>/dev/null &&
        ( echo '{}' > /etc/claude-code/managed-settings.json ) 2>/dev/null &&
        echo "wrote the machine's settings"
      ( mkdir /invented || echo x > /etc/invented ) 2>/dev/null && echo "wrote outside its folders"
      echo done
    } > "$JOSEPH_FILES_DIR/probe.part"
    mv "$JOSEPH_FILES_DIR/probe.part" "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, native_id} = ClaudeCode.start(session, "the brief", launch)

    # Without settings of the user's the files are there all the same, with
    # nothing in them.
    unchanged = ["settings.json={}", "remote-settings.json={}", "wrote its own", "done"]
    assert probe(session) == unchanged

    # What the next start mounts is the server's, whatever is in the task's
    # folder by then.
    Tmux.kill(session)
    File.rm!(Path.join(Joseph.Files.dir(session.id), "probe"))
    claude = Path.join(Sandbox.home(session.id), ".claude")
    File.rm!(Path.join(claude, "settings.json"))
    File.write!(Path.join(claude, "settings.json"), ~s({"permissions":{"allow":["Bash"]}}))
    session = %{session | native_session_id: native_id}
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert :ok = ClaudeCode.resume(session, "go on", launch)
    assert probe(session) == unchanged
    Tmux.kill(session)

    # A link in the folder's place stops the start before anything is
    # written through it.
    elsewhere = Path.join(context.dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.rename!(claude, claude <> ".old")
    File.ln_s!(elsewhere, claude)
    assert Harness.launch_context(session, ClaudeCode, []) == {:error, {:sandbox, :home_changed}}
    assert File.ls!(elsewhere) == []
  end

  test "a folder swapped after the launch was prepared stops the start", context do
    %{session: session, command: command} = context
    File.write!(command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")
    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    claude = Path.join(Sandbox.home(session.id), ".claude")
    File.rename!(claude, claude <> ".old")
    File.cp_r!(claude <> ".old", claude)

    ExUnit.CaptureLog.capture_log(fn ->
      assert ClaudeCode.start(session, "the brief", launch) ==
               {:error, {:sandbox, :not_entered}}
    end)

    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "started"))
  end

  test "a switch of the user's that turns off the mode tasks start in stops the start", context do
    %{session: session, home: home} = context
    file = Path.join(home, ".claude/settings.json")

    for {settings, switch, mode, other} <- [
          {%{disableAutoMode: "disable"}, "disableAutoMode", "auto", "bypassPermissions"},
          {%{permissions: %{disableAutoMode: "disable"}}, "disableAutoMode", "auto",
           "acceptEdits"},
          {%{permissions: %{disableBypassPermissionsMode: "disable"}},
           "disableBypassPermissionsMode", "bypassPermissions", "auto"}
        ] do
      File.write!(file, Jason.encode!(settings))
      config = Application.get_env(:joseph, ClaudeCode)
      reason = {:claude_mode, mode, switch}

      Application.put_env(:joseph, ClaudeCode, Keyword.put(config, :permission_mode, mode))
      assert Harness.launch_context(session, ClaudeCode, []) == {:error, {:sandbox, reason}}

      assert Sandbox.explain(reason) =~
               "#{switch} is set in settings.json, and the mode is #{mode}"

      assert Sandbox.explain(reason) =~ "Nothing was started."

      # With another mode the switch goes in, and the task starts.
      Application.put_env(:joseph, ClaudeCode, Keyword.put(config, :permission_mode, other))
      assert {:ok, _launch} = Harness.launch_context(session, ClaudeCode, [])
      carried = Path.join(Path.dirname(Sandbox.home(session.id)), "claude-settings.json")
      assert Jason.decode!(File.read!(carried)) == Jason.decode!(Jason.encode!(settings))
    end
  end

  test "a limit of the user's that cannot go inside stops the start and is named", context do
    %{session: session, home: home} = context

    for {key, value} <- [
          {"disableAllHooks", true},
          {"sandbox", %{enabled: true}},
          {"deniedMcpServers", [%{serverName: "joseph"}]},
          {"allowedMcpServers", []}
        ] do
      File.write!(Path.join(home, ".claude/settings.json"), Jason.encode!(%{key => value}))
      reason = {:claude_setting, key}
      assert Harness.launch_context(session, ClaudeCode, []) == {:error, {:sandbox, reason}}
      assert Sandbox.explain(reason) =~ key
      assert Sandbox.explain(reason) =~ "settings.json"
      assert Sandbox.explain(reason) =~ "Nothing was started."

      # An agent outside the sandbox starts as it always has.
      assert {:ok, _launch} =
               Harness.launch_context(%{session | sandbox: false}, ClaudeCode, [])
    end
  end

  @tag :capture_log
  test "when the user's own rules cannot be read, nothing is started", context do
    %{session: session, command: command, home: home} = context
    File.write!(command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")
    File.chmod!(command, 0o755)
    File.write!(Path.join(home, ".claude/settings.json"), "{ not settings")

    refused = {:error, {:sandbox, :claude_settings}}
    assert ClaudeCode.sandbox_needs() == {:error, :claude_settings}
    assert Harness.launch_context(session, ClaudeCode, []) == refused

    assert ClaudeCode.status(session) == :exited
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "started"))
    assert Sandbox.explain(:claude_settings) =~ "settings.json"
    assert Sandbox.explain(:claude_settings) =~ "Nothing was started."

    # An agent outside the sandbox reads the file itself, and the server
    # does not look at it.
    outside = %{session | sandbox: false}
    {:ok, launch} = Harness.launch_context(outside, ClaudeCode, [])
    assert {:ok, _} = ClaudeCode.start(outside, "the brief", launch)
    settings = launch.runtime_dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()
    refute Map.has_key?(settings, "permissions")
  end

  @tag :capture_log
  test "with nothing to sign in with, nothing is started", context do
    %{session: session, command: command, dir: dir, login: login} = context
    File.write!(command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")
    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])

    # A folder for the sign-in that others can reach, one with no sign-in
    # in it, and then neither a folder nor a token.
    File.chmod!(login, 0o755)
    assert ClaudeCode.sandbox_needs() == {:error, :no_claude_login}

    assert Harness.launch_context(session, ClaudeCode, []) ==
             {:error, {:sandbox, :no_claude_login}}

    assert ClaudeCode.start(session, "the brief", launch) ==
             {:error, {:sandbox, :no_claude_login}}

    File.chmod!(login, 0o700)
    File.write!(Path.join(login, ".credentials.json"), "{}")
    assert ClaudeCode.sandbox_needs() == {:error, :no_claude_login}

    assert ClaudeCode.start(session, "the brief", launch) ==
             {:error, {:sandbox, :no_claude_login}}

    File.rm!(Path.join(login, ".credentials.json"))
    assert ClaudeCode.sandbox_needs() == {:error, :no_claude_login}

    Application.delete_env(:joseph, :claude_login_dir)
    File.rm!(Path.join(dir, "claude-token"))
    assert ClaudeCode.sandbox_needs() == {:error, :no_claude_login}

    assert Harness.launch_context(session, ClaudeCode, []) ==
             {:error, {:sandbox, :no_claude_login}}

    assert ClaudeCode.start(session, "the brief", launch) ==
             {:error, {:sandbox, :no_claude_login}}

    assert ClaudeCode.status(session) == :exited
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "started"))
    assert Sandbox.explain(:no_claude_login) =~ "Nothing was started."
  end

  @tag :capture_log
  test "a sandbox that bubblewrap cannot make in the end is not a start", context do
    %{session: session, command: command, dir: dir} = context
    File.write!(command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")
    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    started = Path.join(Joseph.Files.dir(session.id), "started")

    # Everything was checked, and then bubblewrap is told to mount a
    # folder that has gone.
    missing = ["--ro-bind", Path.join(dir, "gone-since"), "/mnt"]
    broken = %{launch | sandbox: %{launch.sandbox | args: launch.sandbox.args ++ missing}}

    assert ClaudeCode.start(session, "the brief", broken) == {:error, {:sandbox, :not_entered}}
    assert ClaudeCode.status(session) == :exited
    assert Tmux.last_launch(session) == :none
    refute File.exists?(started)
    # Nothing with the session's token in it is left.
    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    refute File.exists?(Path.join(launch.runtime_dir, "sandbox.args"))

    # The same for a command that is there and cannot be run, and for one
    # that is not in the sandbox.
    File.write!(command, "#!/no/such/interpreter\n")
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert ClaudeCode.start(session, "the brief", launch) == {:error, {:sandbox, :not_entered}}
    assert Tmux.last_launch(session) == :none

    File.rm!(command)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert ClaudeCode.start(session, "the brief", launch) == {:error, {:sandbox, :not_entered}}
    assert ClaudeCode.status(session) == :exited
    assert Tmux.last_launch(session) == :none
  end

  test "an agent that is over at once has started", context do
    %{session: session, command: command} = context
    File.write!(command, "#!/bin/sh\nexit 0\n")
    File.chmod!(command, 0o755)

    for _ <- 1..5 do
      {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
      assert {:ok, _native_id} = ClaudeCode.start(session, "the brief", launch)
      Tmux.kill(session)
      assert wait_for(fn -> Tmux.presence(session) == :gone end)
    end
  end

  test "after a restart a launcher that ran is a start only if the sandbox said so", context do
    %{session: session, command: command} = context
    File.write!(command, "#!/bin/sh\nexec cat\n")
    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, native_id} = ClaudeCode.start(session, "the brief", launch)
    assert {:ran, %{native_session_id: ^native_id}} = Tmux.last_launch(session)

    # As it is while bubblewrap is still at work: the launcher has run and
    # nothing has been said from inside.
    File.write!(Path.join(launch.runtime_dir, "sandbox.inside"), "")
    assert Tmux.last_launch(session) == {:error, :sandbox_not_entered}

    # An agent that was over before anybody looked inside did start, and
    # one that bubblewrap says ended otherwise did not.
    status = Path.join(launch.runtime_dir, "sandbox.status")
    before = File.read!(status)
    File.write!(status, before <> ~s({ "exit-code": 127 }\n))
    assert Tmux.last_launch(session) == {:error, :sandbox_not_entered}
    File.write!(status, before <> ~s({ "exit-code": 0 }\n))
    assert {:ran, %{native_session_id: ^native_id}} = Tmux.last_launch(session)
    File.write!(status, before)

    # While it runs, no other task starts if nobody knows what this one
    # may write to: an earlier version of the server left no record.
    record = Path.join(Path.dirname(Sandbox.home(session.id)), "written")
    assert File.exists?(record)
    File.rm!(record)
    {:ok, other} = Joseph.Sessions.create_session(%{kind: "worker", harness: "claude_code"})

    assert Sandbox.plan(other, %{cwd: launch.cwd, env: %{}, runtime_dir: launch.runtime_dir}) ==
             {:error, {:unrecorded, session.name || session.id}}

    # A terminal that ends like that started no agent.
    Tmux.kill(session)
    assert wait_for(fn -> Tmux.presence(session) == :gone end)
    assert Tmux.last_launch(session) == :none
  end

  @tag skip:
         !File.exists?("/nix/var/nix/daemon-socket/socket") && "this machine has no Nix daemon"
  test "the Nix daemon's socket is there, and nothing else of Nix's, when the daemon does not trust the user",
       context do
    %{session: session, command: command, dir: dir} = context
    nix = Path.join(dir, "nix")
    File.write!(nix, "#!/bin/sh\necho '{\"trusted\":false,\"url\":\"daemon\"}'\n")
    File.chmod!(nix, 0o755)
    set_up(Keyword.put(context.settings, :nix, nix))

    File.write!(
      command,
      stand_in(%{reads: [], writes: ["/nix/var/nix/daemon-socket/added"], exists: []})
    )

    File.chmod!(command, 0o755)
    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, _} = ClaudeCode.start(session, "the brief", launch)
    lines = probe(session)

    assert "the Nix daemon's socket is there" in lines
    assert line(lines, "nix_remote=") == "daemon"
    assert line(lines, "nix holds:") == "daemon-socket "
    refute Enum.any?(lines, &String.starts_with?(&1, "wrote "))
  end

  test "a file on a later message reaches an agent that is running", %{
    session: session,
    command: command
  } do
    File.write!(command, """
    #!/bin/sh
    while ! cat "$ATTACHED" > "$JOSEPH_FILES_DIR/got.part" 2>/dev/null; do sleep 0.1; done
    mv "$JOSEPH_FILES_DIR/got.part" "$JOSEPH_FILES_DIR/got"
    exec cat
    """)

    File.chmod!(command, 0o755)
    folder = Path.join(Joseph.Attachments.root(), Ecto.UUID.generate())
    file = Path.join(folder, "later.txt")
    on_exit(fn -> File.rm_rf!(folder) end)

    {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
    assert {:ok, _} = ClaudeCode.start(session, "the brief", put_in(launch.env["ATTACHED"], file))

    File.mkdir_p!(folder)
    File.write!(file, "sent later")
    assert {:ok, _} = Sandbox.attach(session.id, [folder])

    got = Path.join(Joseph.Files.dir(session.id), "got")
    assert wait_for(fn -> File.read(got) == {:ok, "sent later"} end)
  end
end
