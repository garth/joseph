defmodule Joseph.Harness.CopilotTest do
  # Runs a stand-in for the copilot command in a real tmux session.
  use ExUnit.Case

  @moduletag :tmux

  alias Joseph.Harness.{Copilot, Tmux}
  alias Joseph.Sessions.Session

  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args.part" && mv "$OUT/args.part" "$OUT/args"
  env | grep -E '^(JOSEPH_|COPILOT_|GIT_CONFIG_)' > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
  [ -f "$OUT/screen" ] && cat "$OUT/screen"
  exec cat > "$OUT/input"
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-copilot-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "cwd"))
    File.mkdir_p!(Path.join(dir, "runtime"))
    File.mkdir_p!(Path.join(dir, "files"))

    command = Path.join(dir, "copilot")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)

    Application.put_env(:joseph, Copilot,
      command: command,
      args: ["--extra"],
      home: dir,
      models: ["gpt-5.6-luna", "claude-sonnet-5.5"],
      efforts: ~w(low medium high)
    )

    session = %Session{
      id: Ecto.UUID.generate(),
      status: "starting",
      native_session_id: Ecto.UUID.generate()
    }

    on_exit(fn ->
      Application.delete_env(:joseph, Copilot)
      Tmux.kill(session)
      File.rm_rf!(dir)
    end)

    context = %{
      cwd: Path.join(dir, "cwd"),
      trust_dir: dir,
      runtime_dir: Path.join(dir, "runtime"),
      env: %{
        "OUT" => dir,
        "JOSEPH_MCP_TOKEN" => "the-token",
        "JOSEPH_FILES_DIR" => Path.join(dir, "files")
      },
      cli: "/opt/joseph/bin/joseph",
      instructions: "Be a \"worker\".\nReport back.",
      role: :worker
    }

    %{dir: dir, session: session, context: context}
  end

  defp wait_for(fun, attempts \\ 200) do
    case fun.() do
      falsy when falsy in [nil, false] and attempts > 0 ->
        Process.sleep(50)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  defp read(dir, name) do
    wait_for(fn ->
      case File.read(Path.join(dir, name)) do
        {:ok, content} when content != "" -> content
        _ -> nil
      end
    end)
  end

  defp json(path), do: path |> File.read!() |> Jason.decode!()

  test "the operator's instruction folders are passed on unless they are the server's alone",
       %{session: session, context: context, dir: dir} do
    before =
      for name <- ["COPILOT_CUSTOM_INSTRUCTIONS_DIRS", "JOSEPH_SERVER_ONLY_ENV"],
          do: {name, System.get_env(name)}

    on_exit(fn ->
      for {name, value} <- before,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    System.put_env("COPILOT_CUSTOM_INSTRUCTIONS_DIRS", "/srv/made-up")
    System.put_env("JOSEPH_SERVER_ONLY_ENV", "COPILOT_CUSTOM_INSTRUCTIONS_DIRS")
    ours = "COPILOT_CUSTOM_INSTRUCTIONS_DIRS=#{context.runtime_dir}/instructions"

    assert {:ok, _} = Copilot.start(session, "Fix it.", context)
    assert read(dir, "env") =~ ours <> "\n"
    :ok = Copilot.stop(session)
    File.rm!(Path.join(dir, "env"))

    System.delete_env("JOSEPH_SERVER_ONLY_ENV")
    assert {:ok, _} = Copilot.start(session, "Fix it.", context)
    assert read(dir, "env") =~ ours <> ",/srv/made-up\n"
  end

  test "start launches copilot with the joseph MCP server, hooks, instructions and brief",
       %{dir: dir, session: session, context: context} do
    assert {:ok, native_id} = Copilot.start(session, "Fix it.\nThen test it.", context)
    assert {:ok, ^native_id} = Ecto.UUID.cast(native_id)
    assert Copilot.status(session) == :running

    args = read(dir, "args")
    runtime = context.runtime_dir
    assert args =~ ~r/\A--session-id\n#{native_id}\n--no-auto-update\n/
    assert args =~ "--plugin-dir\n#{runtime}/plugin\n"
    assert args =~ "--additional-mcp-config\n@#{runtime}/mcp.json\n"
    assert args =~ "--no-ask-user\n"
    assert args =~ "--allow-all-tools\n--allow-all-urls\n"
    assert args =~ "--add-dir\n#{Path.join(dir, "files")}\n"
    refute args =~ "--available-tools"
    refute args =~ "--model"
    # A worker's brief is followed by the rule on how to report.
    assert args =~ "--extra\n--interactive=Fix it.\nThen test it.\n\n---\nFrom the Joseph server:"
    assert args =~ "joseph-complete_task"

    # The token reaches the agent's environment and the MCP file, which only
    # the owner may read, but is not on the command line.
    env = read(dir, "env")
    assert env =~ "JOSEPH_MCP_TOKEN=the-token"
    assert env =~ "COPILOT_CUSTOM_INSTRUCTIONS_DIRS=#{runtime}/instructions"
    # The configured folder is the one Copilot uses.
    assert env =~ "COPILOT_HOME=#{dir}\n"
    refute args =~ "the-token"

    # Nor is it in tmux's options for the session, which anyone who can
    # reach the tmux server could read: it is in the launcher, which only
    # the owner may read.
    {tmux_env, 0} =
      System.cmd(Tmux.executable(), [
        "-L",
        Application.get_env(:joseph, Tmux)[:socket],
        "show-environment",
        "-t",
        "=" <> Tmux.name(session)
      ])

    refute tmux_env =~ "the-token"

    # Nor is it left on disk in the launcher, which removed itself as it
    # started.
    refute File.exists?(Path.join(runtime, "launch.sh"))

    # The worker's git uses Joseph's hooks, which refuse forced updates.
    assert env =~ ~r/^GIT_CONFIG_KEY_\d+=core.hooksPath$/m
    assert env =~ "#{runtime}/git-hooks"
    assert File.read!(Path.join([runtime, "git-hooks", "pre-push"])) == Copilot.git_hook_script()

    mcp = json(Path.join(runtime, "mcp.json"))

    assert mcp["mcpServers"]["joseph"] == %{
             "type" => "local",
             "command" => "/opt/joseph/bin/joseph",
             "args" => ["mcp"],
             "env" => context.env,
             "tools" => ["*"]
           }

    assert %File.Stat{mode: mode} = File.stat!(Path.join(runtime, "mcp.json"))
    assert Bitwise.band(mode, 0o077) == 0

    # Copilot reads the instructions from a file ending .instructions.md.
    assert File.read!(Path.join([runtime, "instructions", "joseph.instructions.md"])) =~
             "Be a \"worker\".\nReport back."

    plugin = json(Path.join([runtime, "plugin", ".plugin", "plugin.json"]))
    assert plugin["name"] == "joseph"
    assert plugin["hooks"] == "hooks/hooks.json"

    hooks = json(Path.join([runtime, "plugin", "hooks", "hooks.json"]))["hooks"]
    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal ready"}] = hooks["sessionStart"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal turn_started"}] =
             hooks["userPromptSubmitted"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' signal turn_ended"}] = hooks["agentStop"]

    assert [%{"bash" => "'/opt/joseph/bin/joseph' permission copilot", "timeoutSec" => wait}] =
             hooks["notification"]

    assert wait > 3600
    # No permissionRequest hook: Copilot runs it for every tool call.
    refute Map.has_key?(hooks, "permissionRequest")
    assert [%{"bash" => "sh '" <> _}] = hooks["errorOccurred"]

    # The script for a failed request passes on only a failed model call.
    script = File.read!(Path.join(runtime, "model-failed.sh"))
    assert script =~ ~s(*'"errorContext":"model_call"'*)
    assert script =~ "'/opt/joseph/bin/joseph' signal model_failed"

    # Force pushes are refused: by Copilot's own rules for a flag straight
    # after `git push`, and by a hook for one anywhere after it.
    assert args =~ "--deny-tool\nshell(git push --force:*)\n"
    assert args =~ "--deny-tool\nshell(git push -f:*)\n"
    assert [%{"bash" => "sh '" <> _}] = hooks["preToolUse"]
    assert File.read!(Path.join(runtime, "force-push.sh")) == Copilot.force_push_script()

    # The working directory, and nothing above it, is trusted in Copilot's
    # state file while the agent runs.
    assert json(Path.join(dir, "config.json"))["trustedFolders"] == [context.cwd]
  end

  test "the launcher is private, replaces a link at its name and holds the token only until it runs",
       %{dir: dir, session: session, context: context} do
    # The session's own runtime folder, where stop/1 looks.
    runtime = Joseph.Paths.session_dir(:runtime, session.id)
    on_exit(fn -> File.rm_rf!(runtime) end)
    context = %{context | runtime_dir: runtime}
    elsewhere = Path.join(dir, "elsewhere")
    File.write!(elsewhere, "")
    File.chmod!(elsewhere, 0o644)
    File.ln_s!(elsewhere, Path.join(runtime, "launch.sh"))

    [_sh, path] = Tmux.launcher(runtime, ["true"], %{"JOSEPH_MCP_TOKEN" => "the-token"})
    assert File.read!(elsewhere) == ""
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(path)
    assert File.read!(path) =~ "export JOSEPH_MCP_TOKEN='the-token'\n"
    assert Bitwise.band(File.stat!(path).mode, 0o077) == 0
    File.rm!(path)

    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "env")
    refute File.exists?(Path.join(runtime, "launch.sh"))
    assert File.exists?(Path.join(runtime, "mcp.json"))

    # Stopping takes the token's other file away too.
    :ok = Copilot.stop(session)
    refute File.exists?(Path.join(runtime, "mcp.json"))
  end

  test "a worker reaches its own attachments and files, not every upload",
       %{dir: dir, session: session, context: context} do
    uploads = Joseph.Paths.get(:uploads)
    own = Path.join(uploads, Ecto.UUID.generate())
    other = Path.join(uploads, Ecto.UUID.generate())
    for folder <- [own, other, Path.join(uploads, ".staging")], do: File.mkdir_p!(folder)
    on_exit(fn -> Enum.each([own, other], &File.rm_rf!/1) end)

    assert {:ok, _} = Copilot.start(session, nil, Map.put(context, :attachments, [own]))
    args = read(dir, "args")

    assert args =~ "--add-dir\n#{own}\n"
    assert args =~ "--add-dir\n#{Path.join(dir, "files")}\n"
    refute args =~ "--add-dir\n#{uploads}\n"
    refute args =~ other
    refute args =~ ".staging"
  end

  test "in a linked worktree a worker reaches the worktree's git folder, not the repository's",
       %{dir: dir, session: session, context: context} do
    repo = Path.join(dir, "repo")
    worktree = Path.join(dir, "task")
    git = fn args, cd -> {_, 0} = System.cmd("git", args, cd: cd, stderr_to_stdout: true) end
    File.mkdir_p!(repo)
    git.(["init", "-q", "-b", "main"], repo)

    git.(
      [
        "-c",
        "user.name=T",
        "-c",
        "user.email=t@example.com",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "x"
      ],
      repo
    )

    git.(["worktree", "add", "-q", "-b", "task", worktree], repo)

    assert {:ok, _} = Copilot.start(session, nil, %{context | cwd: worktree})
    args = read(dir, "args")

    common = Path.join(repo, ".git")
    assert args =~ "--add-dir\n#{Path.join([common, "worktrees", "task"])}\n"
    refute args =~ "--add-dir\n#{common}\n"
    :ok = Copilot.stop(session)
    wait_for(fn -> not Tmux.alive?(session) end)

    # A .git file copied from that worktree into another folder leads to
    # the worktree's git folder, whose link back names the worktree: the
    # other folder gets no git folder, so not the worktree's HEAD and index.
    copy = Path.join(dir, "copy")
    File.mkdir_p!(copy)
    File.cp!(Path.join(worktree, ".git"), Path.join(copy, ".git"))
    File.rm(Path.join(dir, "args"))
    assert {:ok, _} = Copilot.start(session, nil, %{context | cwd: copy})
    refute read(dir, "args") =~ Path.join(common, "worktrees")
  end

  test "a .git file that leads to a repository's shared git folder adds no git folder",
       %{dir: dir, session: session, context: context} do
    git = fn args, cd -> {_, 0} = System.cmd("git", args, cd: cd, stderr_to_stdout: true) end
    checkout = Path.join(dir, "checkout")
    separate = Path.join(dir, "separate.git")
    File.mkdir_p!(checkout)
    git.(["init", "-q", "-b", "main", "--separate-git-dir", separate, checkout], dir)
    assert File.regular?(Path.join(checkout, ".git"))

    # And a .git file written by hand, naming another repository's folder.
    other = Path.join(dir, "other")
    File.mkdir_p!(other)
    git.(["init", "-q", "-b", "main", other], dir)
    by_hand = Path.join(dir, "by-hand")
    File.mkdir_p!(by_hand)
    File.write!(Path.join(by_hand, ".git"), "gitdir: #{Path.join(other, ".git")}\n")

    for cwd <- [checkout, by_hand] do
      File.rm(Path.join(dir, "args"))
      assert {:ok, _} = Copilot.start(session, nil, %{context | cwd: cwd})
      args = read(dir, "args")
      refute args =~ separate
      refute args =~ Path.join(other, ".git")
      :ok = Copilot.stop(session)
      wait_for(fn -> not Tmux.alive?(session) end)
    end
  end

  test "the trust given at launch is taken back when the agent stops, unless another runs there",
       %{dir: dir, session: session, context: context} do
    config = Path.join(dir, "config.json")
    runtime_root = Joseph.Paths.get(:runtime)
    # An earlier version trusted the folder that holds every task.
    File.write!(
      config,
      Jason.encode!(%{"trustedFolders" => ["/home/someone", Joseph.Paths.get(:scratch)]})
    )

    runtime = fn s -> s.id |> then(&Path.join(runtime_root, &1)) |> tap(&File.mkdir_p!/1) end
    other = %Session{id: Ecto.UUID.generate(), status: "starting"}

    on_exit(fn ->
      Tmux.kill(other)
      File.rm_rf!(Path.join(runtime_root, session.id))
      File.rm_rf!(Path.join(runtime_root, other.id))
    end)

    assert {:ok, _} = Copilot.start(session, nil, %{context | runtime_dir: runtime.(session)})
    read(dir, "args")
    File.rm!(Path.join(dir, "args"))
    assert {:ok, _} = Copilot.start(other, nil, %{context | runtime_dir: runtime.(other)})
    read(dir, "args")

    assert json(config)["trustedFolders"] == ["/home/someone", context.cwd]

    # The other agent still runs in the same folder, so it stays trusted.
    :ok = Copilot.stop(session)
    assert json(config)["trustedFolders"] == ["/home/someone", context.cwd]

    :ok = Copilot.stop(other)
    assert json(config)["trustedFolders"] == ["/home/someone"]
  end

  test "Joseph's own agent has only the server's tools",
       %{dir: dir, session: session, context: context} do
    assert {:ok, _} = Copilot.start(session, "Hello.", %{context | role: :coordinator})

    args = read(dir, "args")
    assert args =~ "--available-tools\njoseph\n--allow-all-tools\n--disable-builtin-mcps\n"
    # Joseph has no shell to push with.
    refute args =~ "--deny-tool"
    hooks = json(Path.join([context.runtime_dir, "plugin", "hooks", "hooks.json"]))["hooks"]
    refute Map.has_key?(hooks, "preToolUse")
    assert String.ends_with?(args, "--interactive=Hello.\n")
    refute args =~ "--add-dir"
    refute args =~ "From the Joseph server"
    refute read(dir, "env") =~ "GIT_CONFIG_"
  end

  test "the permissions setting decides how a worker runs",
       %{dir: dir, session: session, context: context} do
    config = Application.get_env(:joseph, Copilot)

    for {setting, expected, unexpected} <- [
          {"allow-all", "--allow-all\n", "--allow-all-tools"},
          {"ask", "--allow-tool\njoseph\n", "--allow-all"}
        ] do
      Application.put_env(:joseph, Copilot, Keyword.put(config, :permissions, setting))
      File.rm(Path.join(dir, "args"))
      assert {:ok, _} = Copilot.start(session, nil, context)
      args = read(dir, "args")
      assert args =~ expected
      refute args =~ unexpected
      # Force pushes are refused whatever the mode.
      assert args =~ "--deny-tool\nshell(git push -f:*)\n"
      :ok = Copilot.stop(session)
      wait_for(fn -> not Tmux.alive?(session) end)
    end
  end

  test "the block on force pushes can be turned off",
       %{dir: dir, session: session, context: context} do
    config = Application.get_env(:joseph, Copilot)
    Application.put_env(:joseph, Copilot, Keyword.put(config, :block_force_push, false))

    assert {:ok, _} = Copilot.start(session, nil, context)
    args = read(dir, "args")
    refute args =~ "--deny-tool"
    hooks = json(Path.join([context.runtime_dir, "plugin", "hooks", "hooks.json"]))["hooks"]
    refute Map.has_key?(hooks, "preToolUse")
  end

  test "start and resume pass the model and effort; resume takes the session ID",
       %{dir: dir, session: session, context: context} do
    session = %{session | model: "gpt-5.6-luna", effort: "high"}
    assert {:ok, native_id} = Copilot.start(session, "Fix it.", context)
    args = read(dir, "args")
    assert args =~ "--model\ngpt-5.6-luna\n--reasoning-effort\nhigh\n"
    :ok = Copilot.stop(session)
    File.rm!(Path.join(dir, "args"))

    assert {:error, :no_native_session_id} =
             Copilot.resume(%{session | native_session_id: "not-a-uuid"}, "More.", context)

    assert :ok = Copilot.resume(%{session | native_session_id: native_id}, "More.", context)
    args = read(dir, "args")
    assert args =~ ~r/\A--resume\n#{native_id}\n--no-auto-update\n/
    assert args =~ "--model\ngpt-5.6-luna\n"
    # A later message gets no footer: only the brief does.
    assert String.ends_with?(args, "--interactive=More.\n")
  end

  test "send types a message in and presses Enter", %{
    dir: dir,
    session: session,
    context: context
  } do
    File.cp!("test/support/fixtures/copilot/idle.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")
    assert wait_for(fn -> Copilot.send(session, "Next step.") == :ok end)
    assert wait_for(fn -> File.read(Path.join(dir, "input")) == {:ok, "Next step.\n"} end)
  end

  test "a dialog on the screen is what the agent waits at",
       %{dir: dir, session: session, context: context} do
    File.cp!("test/support/fixtures/copilot/trust.screen", Path.join(dir, "screen"))
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")

    assert %{kind: "trust_prompt", message: "Confirm folder trust: Do you trust" <> _} =
             wait_for(fn -> Copilot.screen_waiting(session) end)

    assert {:hold, :dialog} = Copilot.interject(session, "Also this.")
  end

  # The path prompt of the fixture, asking about `shown` (what its box
  # holds) and with answer `marked` chosen.
  defp path_screen(dir, shown, marked \\ 1) do
    original = "/etc/hostname -> /nix/store/w1739y17vwffy0q3c916dwlpl62zdsmd-etc-hostname"
    width = String.length(original)
    assert String.length(shown) <= width

    screen =
      "test/support/fixtures/copilot/path.screen"
      |> File.read!()
      |> String.replace(original, String.pad_trailing(shown, width))

    screen = if String.contains?(shown, "->"), do: screen, else: without_note(screen)

    screen =
      if marked == 2,
        do:
          screen
          |> String.replace("❯ 1. Yes", "  1. Yes")
          |> String.replace("  2. Yes, and remember", "❯ 2. Yes, and remember"),
        else: screen

    File.write!(Path.join(dir, "screen"), screen)
  end

  # The fixture's dialog says a link's target is what counts only when it
  # shows a link.
  defp without_note(screen) do
    String.replace(screen, ~r/\n[^\n]*Permission is checked against[^\n]*\n[^\n]*/u, "")
  end

  # Writes the session's log, with Copilot waiting on a path prompt for
  # `path`.
  defp waiting_on(dir, session, path) do
    log = Path.join([dir, "session-state", session.native_session_id, "events.jsonl"])
    File.mkdir_p!(Path.dirname(log))

    lines = [
      %{"type" => "session.start", "data" => %{}},
      %{
        "type" => "permission.requested",
        "data" => %{
          "requestId" => "req-" <> path,
          "promptRequest" => %{"kind" => "path", "paths" => [path], "accessKind" => "shell"}
        }
      }
    ]

    File.write!(log, Enum.map(lines, &[Jason.encode!(&1), "\n"]))
  end

  # A request for a path prompt, as the server pins it when it opens.
  defp prompt_for(session, path) do
    Copilot.pin_prompt(session, %{
      "tool_input" => %{"message" => "Path permission needed: " <> path},
      "screen" => true
    })
  end

  defp on_screen(session, context, dir) do
    File.rm(Path.join(dir, "input"))
    assert {:ok, _} = Copilot.start(session, nil, context)
    read(dir, "args")
    wait_for(fn -> Copilot.screen_waiting(session) end)
  end

  defp typed(dir) do
    case File.read(Path.join(dir, "input")) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  test "an approved permission prompt is answered with Enter, only while its own box names it",
       %{dir: dir, session: session, context: context} do
    # A short folder, so that the paths fit the fixture's box.
    short = Path.join("/tmp", "jc#{System.unique_integer([:positive])}")
    File.mkdir_p!(short)
    on_exit(fn -> File.rm_rf!(short) end)
    File.write!(Path.join(short, "target"), "")
    File.ln_s!(Path.join(short, "target"), Path.join(short, "link"))
    link = Path.join(short, "link")

    path_screen(dir, "#{link} -> #{short}/target")
    waiting_on(dir, session, link)
    on_screen(session, context, dir)

    # Text above the dialog names /etc/hostname, but the dialog does not.
    assert {:error, :other_dialog} =
             Copilot.answer_prompt(session, prompt_for(session, "/etc/hostname"), %{
               "behavior" => "allow"
             })

    # A path that only begins what the box holds is not it.
    assert {:error, :other_dialog} =
             Copilot.answer_prompt(session, prompt_for(session, Path.join(short, "lin")), %{
               "behavior" => "allow"
             })

    assert {:error, :other_dialog} =
             Copilot.answer_prompt(session, prompt_for(session, short), %{"behavior" => "allow"})

    Process.sleep(200)
    assert typed(dir) == ""

    assert :ok =
             Copilot.answer_prompt(session, prompt_for(session, link), %{"behavior" => "allow"})

    assert wait_for(fn -> typed(dir) == "\n" end)
  end

  test "an approval is refused when a link has been pointed elsewhere since the request opened",
       %{dir: dir, session: session, context: context} do
    short = Path.join("/tmp", "jc#{System.unique_integer([:positive])}")
    File.mkdir_p!(short)
    on_exit(fn -> File.rm_rf!(short) end)
    File.write!(Path.join(short, "target"), "")
    File.write!(Path.join(short, "other"), "")
    link = Path.join(short, "link")
    File.ln_s!(Path.join(short, "target"), link)

    path_screen(dir, "#{link} -> #{short}/target")
    waiting_on(dir, session, link)
    on_screen(session, context, dir)
    request = prompt_for(session, link)

    # Copilot showed the target the link had when it asked; it now leads
    # somewhere else.
    File.rm!(link)
    File.ln_s!(Path.join(short, "other"), link)

    assert {:error, :target_changed} =
             Copilot.answer_prompt(session, request, %{"behavior" => "allow"})

    Process.sleep(200)
    assert typed(dir) == ""
  end

  test "a request is pinned to the one Copilot's log shows it waiting on",
       %{dir: dir, session: session} do
    waiting_on(dir, session, "/srv/data/a.csv")

    assert %{"copilot_request" => %{"id" => "req-/srv/data/a.csv", "kind" => "path"}} =
             prompt_for(session, "/srv/data/a.csv")

    # A notification about another path is not pinned to it.
    refute Map.has_key?(prompt_for(session, "/srv/data/b.csv"), "copilot_request")

    # A shell command: its text goes with the request, for the web app.
    log = Path.join([dir, "session-state", session.native_session_id, "events.jsonl"])

    File.write!(
      log,
      Jason.encode!(%{
        "type" => "permission.requested",
        "data" => %{
          "requestId" => "c1",
          "promptRequest" => %{"kind" => "commands", "fullCommandText" => "cat /etc/hostname"}
        }
      }) <> "\n"
    )

    pinned =
      Copilot.pin_prompt(session, %{
        "tool_input" => %{"message" => "Copilot wants to run a command"},
        "screen" => true
      })

    assert %{
             "copilot_request" => %{"id" => "c1", "kind" => "commands"},
             "tool_input" => %{"command" => "cat /etc/hostname"}
           } = pinned

    # With two waiting, which one the notification is about cannot be told.
    File.write!(log, File.read!(log) <> String.replace(File.read!(log), "c1", "c2"))
    refute Map.has_key?(prompt_for(session, "/srv/data/a.csv"), "copilot_request")
  end

  test "a box drawn like a dialog above the real one supplies neither the path nor the answer",
       %{dir: dir, session: session, context: context} do
    fixture = File.read!("test/support/fixtures/copilot/path.screen")
    original = "/etc/hostname -> /nix/store/w1739y17vwffy0q3c916dwlpl62zdsmd-etc-hostname"
    [_above, box] = String.split(fixture, "\e[90m╭", parts: 2)
    box = "\e[90m╭" <> box
    width = String.length(original)

    # Above: one with /tmp/fake in its box and the one-time Yes chosen.
    fake = String.replace(box, original, String.pad_trailing("/tmp/fake", width))

    # At the bottom, the real one, about another path, with "remember" chosen.
    real =
      box
      |> String.replace(original, String.pad_trailing("/tmp/real", width))
      |> String.replace("❯ 1. Yes", "  1. Yes")
      |> String.replace("  2. Yes, and remember", "❯ 2. Yes, and remember")

    File.write!(Path.join(dir, "screen"), fake <> "\n" <> without_note(real))
    waiting_on(dir, session, "/tmp/real")
    on_screen(session, context, dir)

    assert {:error, :other_dialog} =
             Copilot.answer_prompt(session, prompt_for(session, "/tmp/fake"), %{
               "behavior" => "allow"
             })

    assert {:error, :not_once} =
             Copilot.answer_prompt(session, prompt_for(session, "/tmp/real"), %{
               "behavior" => "allow"
             })

    Process.sleep(200)
    assert typed(dir) == ""
  end

  test "an approval is typed only while the one-time Yes is chosen; a refusal is Escape",
       %{dir: dir, session: session, context: context} do
    short = Path.join("/tmp", "jc#{System.unique_integer([:positive])}")
    File.mkdir_p!(short)
    on_exit(fn -> File.rm_rf!(short) end)
    path = Path.join(short, "file")

    # The answer marked is the one that remembers the path for the session.
    path_screen(dir, path, 2)
    waiting_on(dir, session, path)
    on_screen(session, context, dir)

    assert {:error, :not_once} =
             Copilot.answer_prompt(session, prompt_for(session, path), %{"behavior" => "allow"})

    Process.sleep(200)
    assert typed(dir) == ""

    assert :ok =
             Copilot.answer_prompt(session, prompt_for(session, path), %{"behavior" => "deny"})

    # cat sees the Escape once a line ends.
    :ok = Tmux.send_key(session, "Enter")
    assert wait_for(fn -> typed(dir) == "\e\n" end)
  end

  test "an agent whose terminal has gone waits at nothing and answers nothing",
       %{session: session} do
    assert Copilot.screen_waiting(session) == nil

    assert {:error, _} =
             Copilot.answer_prompt(session, %{"tool_input" => %{"message" => "x: y"}}, %{
               "behavior" => "allow"
             })
  end

  test "a notification of a prompt is what the agent waits at" do
    data = %{
      "notification_type" => "permission_prompt",
      "title" => "Permission needed",
      "message" => "Path permission needed: /etc/hostname"
    }

    assert Copilot.waiting_at(%Session{}, data) == %{
             kind: "permission_prompt",
             message: "Permission needed: Path permission needed: /etc/hostname"
           }

    assert Copilot.waiting_at(%Session{}, %{"notification_type" => "agent_idle"}) == nil
  end

  test "the models and efforts are the configured ones" do
    assert Copilot.options() == %{
             models: ["gpt-5.6-luna", "claude-sonnet-5.5"],
             efforts: ~w(low medium high)
           }
  end
end
