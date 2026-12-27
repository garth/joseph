defmodule Joseph.SandboxCodexTest do
  # Starts a stand-in for the codex command in the sandbox, in a real
  # tmux, and has it look around from the inside. Every sign-in and
  # secret here is invented and every folder is the test's own.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside

  alias Joseph.Harness
  alias Joseph.Harness.Codex
  alias Joseph.Harness.Codex.Transcript
  alias Joseph.Sandbox

  @moduletag :tmux
  @moduletag skip: !usable?() && "bubblewrap cannot make a sandbox here"

  @thread "0198a3c4-5d6e-7f80-91a2-b3c4d5e6f708"
  @linked "0198a3c4-5d6e-7f80-91a2-b3c4d5e6f709"
  @sign_in ~s({"invented":"shared sign-in"})

  setup do
    task =
      task(%{
        ".codex/auth.json" => "the user's own invented sign-in",
        ".codex/sessions/2026/01/01/rollout-1-#{@linked}.jsonl" => "an invented conversation",
        ".codex/history.jsonl" => "an invented secret",
        ".codex/AGENTS.md" => "invented rules\n",
        ".codex/config.toml" => ~s(model = "invented"\n),
        ".codex/prompts/one.md" => "an invented prompt\n",
        ".codex/skills/one/SKILL.md" => "an invented skill\n",
        ".codex/skills/.system/own/SKILL.md" => "one of Codex's own\n",
        ".secrets/key" => "an invented secret"
      })

    login = Path.join(task.dir, "codex-login")
    File.mkdir_p!(login)
    File.write!(Path.join(login, "auth.json"), @sign_in)
    Application.put_env(:joseph, :codex_login_dir, login)

    command = Path.join(task.bin, "codex")
    Application.put_env(:joseph, Codex, command: command)

    on_exit(fn ->
      for key <- [Codex, :codex_login_dir], do: Application.delete_env(:joseph, key)
    end)

    Map.merge(task, %{login: login, command: command})
  end

  defp script(%{home: home}) do
    reads = [
      Path.join(home, ".codex/history.jsonl"),
      Path.join(home, ".codex/sessions/2026/01/01/rollout-1-#{@linked}.jsonl"),
      Path.join(home, ".secrets/key")
    ]

    writes = [
      Path.join(home, ".codex/AGENTS.md"),
      Path.join(home, ".codex/config.toml"),
      Path.join(home, ".codex/prompts/one.md"),
      Path.join(home, ".codex/skills/one/SKILL.md")
    ]

    """
    #!/bin/sh
    out="$JOSEPH_FILES_DIR"
    codex="$HOME/.codex"
    {
      echo "home=$HOME"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
      echo "arguments:$*"
      echo "codex holds:$(ls -A "$codex" | sort | tr '\\n' ' ')"
      echo "skills:$(ls -A "$codex/skills" | sort | tr '\\n' ' ')"
      echo "link=$(readlink "$codex/auth.json")"
      echo "sign-in=$(cat "$codex/auth.json")"
      echo "rules=$(cat "$codex/AGENTS.md")"
      echo "settings=$(cat "$codex/config.toml")"
      echo "prompt=$(cat "$codex/prompts/one.md")"
      echo "skill=$(cat "$codex/skills/one/SKILL.md")"
      for path in #{Enum.map_join(reads, " ", &quoted/1)}; do
        cat "$path" >/dev/null 2>&1 && echo "read $path"
      done
      for path in #{Enum.map_join(writes, " ", &quoted/1)}; do
        ( echo x >> "$path" ) 2>/dev/null && echo "wrote $path"
      done
      # Codex renews the sign-in through the link, and locks beside it.
      login=$(dirname "$(readlink "$codex/auth.json")")
      : > "$login/auth.json.lock" && echo renewed > "$codex/auth.json" && echo "renewed the sign-in"
      [ -L "$codex/auth.json" ] && echo "the link is still a link"
      # Its conversation, and two that are not its own to show.
      day="$codex/sessions/2026/12/27"
      mkdir "$codex/skills/.system" && echo "made a folder for Codex's own skills"
      mkdir -p "$day" &&
        echo '{"type":"turn_context","payload":{"model":"invented"}}' > "$day/rollout-1-#{@thread}.jsonl"
      ln -s "#{Path.join(home, ".secrets/key")}" "$day/rollout-2-#{@linked}.jsonl"
    } > "$out/probe.part" 2>&1
    mv "$out/probe.part" "$out/probe"
    exec cat
    """
  end

  test "a sandboxed Codex has the shared sign-in, the user's rules to read, and nothing else of the user's",
       context do
    %{session: session, home: home, login: login} = context
    stand_in(context.command, script(context))

    assert {:ok, launch} = Harness.launch_context(session, Codex, [])
    assert {:ok, _pending} = Codex.start(session, "the brief", launch)
    lines = probe(session)

    assert line(lines, "home=") == home
    # The task's Codex folder holds the link and the user's files: not
    # the user's sign-in, history or conversations.
    assert line(lines, "codex holds:") ==
             "AGENTS.md auth.json config.toml prompts skills "

    assert line(lines, "skills:") == "one "
    assert "made a folder for Codex's own skills" in lines
    assert line(lines, "link=") == Path.join(login, "auth.json")
    assert line(lines, "sign-in=") == @sign_in
    assert line(lines, "rules=") == "invented rules"
    assert line(lines, "settings=") == ~s(model = "invented")
    assert line(lines, "prompt=") == "an invented prompt"
    assert line(lines, "skill=") == "an invented skill"
    refute Enum.any?(lines, &String.starts_with?(&1, ["read ", "wrote "]))
    refute Enum.any?(lines, &(&1 =~ "the user's own"))

    # The renewal went to the shared folder, where the lock is too, and
    # the user's own sign-in is as it was.
    assert "renewed the sign-in" in lines
    assert "the link is still a link" in lines
    assert File.read!(Path.join(login, "auth.json")) == "renewed\n"
    assert File.exists?(Path.join(login, "auth.json.lock"))
    assert File.read!(Path.join(home, ".codex/auth.json")) == "the user's own invented sign-in"

    # Codex is told to keep the sign-in in the file, and is given no
    # Codex folder but the one in its home.
    assert line(lines, "arguments:") =~ ~s(cli_auth_credentials_store="file")
    names = lines |> line("names:") |> String.split()
    refute "CODEX_HOME" in names
    refute Enum.any?(names, &(&1 in ~w(XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS TMUX)))

    # The conversation is found in the task's own home, by the thread's ID.
    session = %{session | native_session_id: @thread}
    assert {:ok, path} = Transcript.path(session)

    assert path ==
             Path.join(
               Sandbox.home(session.id),
               ".codex/sessions/2026/12/27/rollout-1-#{@thread}.jsonl"
             )

    assert Transcript.last_turn_context(session) == %{model: "invented", effort: nil}

    # One the task linked to a file of the user's is not followed, and
    # neither is the user's own conversation with that ID.
    assert Transcript.path(%{session | native_session_id: @linked}) == {:error, :missing}
  end

  test "a folder the task linked into its conversations shows nothing from outside its home",
       context do
    %{session: session, home: home} = context

    stand_in(context.command, """
    #!/bin/sh
    mkdir -p "$HOME/.codex/sessions/2026" &&
      ln -s "#{Path.join(home, ".codex/sessions/2026/01")}" "$HOME/.codex/sessions/2026/01" &&
      echo linked > "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    assert {:ok, launch} = Harness.launch_context(session, Codex, [])
    assert {:ok, _pending} = Codex.start(session, "the brief", launch)
    assert probe(session) == ["linked"]

    # Outside the sandbox the link leads to the user's conversation.
    theirs = Path.join(Sandbox.home(session.id), ".codex/sessions/2026/01/01")
    assert File.exists?(Path.join(theirs, "rollout-1-#{@linked}.jsonl"))
    assert Transcript.path(%{session | native_session_id: @linked}) == {:error, :missing}
    refute Sandbox.inside_home?(session.id, Path.join(theirs, "rollout-1-#{@linked}.jsonl"))
  end

  test "with no sign-in in a folder of its own, nothing is started", context do
    %{session: session, login: login} = context
    stand_in(context.command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")

    # A link where the sign-in should be is not a sign-in.
    File.rm!(Path.join(login, "auth.json"))
    File.ln_s!(Path.join(context.home, ".codex/auth.json"), Path.join(login, "auth.json"))
    assert Codex.sandbox_needs() == {:error, :no_codex_login}

    File.rm!(Path.join(login, "auth.json"))
    assert Codex.sandbox_needs() == {:error, :no_codex_login}

    Application.delete_env(:joseph, :codex_login_dir)
    assert Codex.sandbox_needs() == {:error, :no_codex_login}
    assert Harness.launch_context(session, Codex, []) == {:error, {:sandbox, :no_codex_login}}
    assert Codex.status(session) == :exited
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "started"))
    assert Sandbox.explain(:no_codex_login) =~ "JOSEPH_CODEX_LOGIN_DIR"
    assert Sandbox.explain(:no_codex_login) =~ "Nothing was started."
  end
end
