defmodule Joseph.SandboxCopilotTest do
  # Starts a stand-in for the copilot command in the sandbox, in a real
  # tmux, and has it look around from the inside. Every token and secret
  # here is invented and every folder is the test's own.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside

  alias Joseph.Harness
  alias Joseph.Harness.Copilot
  alias Joseph.Harness.Copilot.Transcript
  alias Joseph.Sandbox

  @moduletag :tmux
  @moduletag skip: !usable?() && "bubblewrap cannot make a sandbox here"

  @token "github_pat_invented_0123456789"
  @theirs "0198a3c4-5d6e-7f80-91a2-b3c4d5e6f709"

  setup do
    token_file =
      Path.join(
        System.tmp_dir!(),
        "joseph-test/copilot-token-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.dirname(token_file))
    File.write!(token_file, @token <> "\n")

    task =
      task(
        %{
          ".copilot/config.json" => ~s({"invented":"the user's own accounts"}),
          ".copilot/mcp-config.json" => "an invented secret",
          ".copilot/session-state/#{@theirs}/events.jsonl" => "an invented conversation",
          ".copilot/settings.json" => ~s({"invented":"settings"}\n),
          ".copilot/copilot-instructions.md" => "invented rules\n",
          ".copilot/skills/one/SKILL.md" => "an invented skill\n",
          ".config/gh/hosts.yml" => "an invented GitHub login",
          ".secrets/key" => "an invented secret"
        },
        copilot_token_file: token_file
      )

    command = Path.join(task.bin, "copilot")
    # The folder Copilot uses outside the sandbox, with its trust file.
    outside = Path.join(task.home, ".copilot")
    Application.put_env(:joseph, Copilot, command: command, home: outside)

    on_exit(fn ->
      Application.delete_env(:joseph, Copilot)
      File.rm(token_file)
    end)

    Map.merge(task, %{command: command, token_file: token_file, outside: outside})
  end

  defp script(%{home: home}) do
    reads = [
      Path.join(home, ".copilot/config.json"),
      Path.join(home, ".copilot/mcp-config.json"),
      Path.join(home, ".copilot/settings.json"),
      Path.join(home, ".copilot/session-state/#{@theirs}/events.jsonl"),
      Path.join(home, ".config/gh/hosts.yml"),
      Path.join(home, ".secrets/key")
    ]

    writes = [
      Path.join(home, ".copilot/copilot-instructions.md"),
      Path.join(home, ".copilot/skills/one/SKILL.md")
    ]

    """
    #!/bin/sh
    out="$JOSEPH_FILES_DIR"
    copilot="$HOME/.copilot"
    {
      echo "home=$HOME"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')"
      echo "token=$COPILOT_GITHUB_TOKEN"
      echo "allow=$COPILOT_ALLOW_ALL"
      echo "hooks=$(env | grep -c core.hooksPath)"
      # Not echo, which in some shells turns \\n in a word into a new line.
      printf 'arguments:%s\\n' "$*"
      echo "copilot holds:$(ls -A "$copilot" | sort | tr '\\n' ' ')"
      echo "rules=$(cat "$copilot/copilot-instructions.md")"
      echo "skill=$(cat "$copilot/skills/one/SKILL.md")"
      for path in #{Enum.map_join(reads, " ", &quoted/1)}; do
        cat "$path" >/dev/null 2>&1 && echo "read $path"
      done
      for path in #{Enum.map_join(writes, " ", &quoted/1)}; do
        ( echo x >> "$path" ) 2>/dev/null && echo "wrote $path"
      done
      # Its conversation, under the ID it was given, and one that is a
      # link to a file of the user's.
      while [ "$#" -gt 1 ] && [ "$1" != "--session-id" ]; do shift; done
      mkdir -p "$copilot/session-state/$2" "$copilot/session-state/#{@theirs}" &&
        echo '{"type":"assistant.message","data":{"content":"hello","model":"invented"}}' \\
          > "$copilot/session-state/$2/events.jsonl"
      ln -s "#{Path.join(home, ".secrets/key")}" "$copilot/session-state/#{@theirs}/events.jsonl"
    } > "$out/probe.part" 2>&1
    mv "$out/probe.part" "$out/probe"
    exec cat
    """
  end

  test "a sandboxed Copilot signs in with the token, and has nothing of the user's accounts",
       context do
    %{session: session, home: home, outside: outside} = context
    stand_in(context.command, script(context))

    assert {:ok, launch} = Harness.launch_context(session, Copilot, [])
    assert {:ok, native_id} = Copilot.start(session, "the brief", launch)
    lines = probe(session)

    assert line(lines, "home=") == home
    assert line(lines, "token=") == @token
    # The folder is trusted without a file written for it, and the files
    # an agent reaches are the sandbox's to limit.
    assert line(lines, "allow=") == "true"
    assert line(lines, "arguments:") =~ "--allow-all-tools --allow-all-urls"
    assert line(lines, "arguments:") =~ "--allow-all-paths"
    refute line(lines, "arguments:") =~ "--add-dir"

    names = lines |> line("names:") |> String.split()
    refute Enum.any?(names, &(&1 in ~w(COPILOT_HOME GH_TOKEN GITHUB_TOKEN XDG_RUNTIME_DIR)))
    # No git hooks of the adapter's take the place of the sandbox's git settings.
    assert line(lines, "hooks=") == "0"

    # Its Copilot folder holds the user's rules and skills to read, and
    # not their settings, accounts, MCP servers or conversations.
    assert line(lines, "copilot holds:") == "copilot-instructions.md skills "
    assert line(lines, "rules=") == "invented rules"
    assert line(lines, "skill=") == "an invented skill"
    refute Enum.any?(lines, &String.starts_with?(&1, ["read ", "wrote "]))

    # Nothing was written to the user's own Copilot folder for the trust.
    assert File.read!(Path.join(outside, "config.json")) ==
             ~s({"invented":"the user's own accounts"})

    refute File.exists?(Path.join(outside, "joseph-trust.json"))

    # The token is in no file the launch left, and not on the screen.
    refute File.exists?(Path.join(launch.runtime_dir, "launch.sh"))
    refute File.read!(Path.join(launch.runtime_dir, "mcp.json")) =~ @token
    assert {:ok, screen} = Joseph.Harness.Tmux.capture(session)
    refute screen =~ @token

    # The conversation is found in the task's own home.
    session = %{session | native_session_id: native_id}
    assert {:ok, path} = Transcript.path(session)

    assert path ==
             Path.join(
               Sandbox.home(session.id),
               ".copilot/session-state/#{native_id}/events.jsonl"
             )

    assert Transcript.last_message(session) == "hello"

    # One the task linked to a file of the user's is not followed, and
    # neither is the user's own conversation with that ID.
    assert Transcript.path(%{session | native_session_id: @theirs}) == {:error, :missing}
  end

  test "with Copilot's own rules, the folder is not trusted for it", context do
    %{session: session} = context
    Application.put_env(:joseph, Copilot, command: context.command, permissions: "ask")

    stand_in(context.command, """
    #!/bin/sh
    echo "allow=$COPILOT_ALLOW_ALL" > "$JOSEPH_FILES_DIR/probe.part"
    printf 'arguments:%s\\n' "$*" >> "$JOSEPH_FILES_DIR/probe.part"
    mv "$JOSEPH_FILES_DIR/probe.part" "$JOSEPH_FILES_DIR/probe"
    exec cat
    """)

    assert {:ok, launch} = Harness.launch_context(session, Copilot, [])
    assert {:ok, _id} = Copilot.start(session, "the brief", launch)
    lines = probe(session)

    assert line(lines, "allow=") == ""
    assert line(lines, "arguments:") =~ "--allow-tool joseph"
    assert line(lines, "arguments:") =~ "--add-dir"
    refute line(lines, "arguments:") =~ "--allow-all"
  end

  test "with no token to sign in with, nothing is started", context do
    %{session: session, token_file: token_file} = context
    stand_in(context.command, "#!/bin/sh\ntouch \"$JOSEPH_FILES_DIR/started\"\nexec cat\n")
    {:ok, launch} = Harness.launch_context(session, Copilot, [])

    # A file that holds more than a token is not one.
    File.write!(token_file, "two\nlines\n")
    assert Copilot.sandbox_needs() == {:error, :no_copilot_token}
    assert Copilot.start(session, "the brief", launch) == {:error, {:sandbox, :no_copilot_token}}

    # Only a fine-grained token can be one for Copilot's requests alone:
    # the kinds that open the user's repositories too are refused.
    for token <- ~w(gho_invented0123456789 ghp_invented0123456789 ghu_invented0123456789) do
      File.write!(token_file, token <> "\n")
      assert Copilot.sandbox_needs() == {:error, :copilot_token_kind}

      assert Copilot.start(session, "the brief", launch) ==
               {:error, {:sandbox, :copilot_token_kind}}

      assert Harness.launch_context(session, Copilot, []) ==
               {:error, {:sandbox, :copilot_token_kind}}
    end

    assert Sandbox.explain(:copilot_token_kind) =~ "github_pat_"
    assert Sandbox.explain(:copilot_token_kind) =~ "Nothing was started."
    refute Sandbox.explain(:copilot_token_kind) =~ "invented"

    File.rm!(token_file)
    assert Copilot.sandbox_needs() == {:error, :no_copilot_token}
    assert Harness.launch_context(session, Copilot, []) == {:error, {:sandbox, :no_copilot_token}}
    assert Copilot.status(session) == :exited
    refute File.exists?(Path.join(Joseph.Files.dir(session.id), "started"))
    assert Sandbox.explain(:no_copilot_token) =~ "JOSEPH_SANDBOX_COPILOT_TOKEN_FILE"
    assert Sandbox.explain(:no_copilot_token) =~ "Nothing was started."
  end
end
