defmodule Joseph.ServerEnvTest do
  # What the server starts does not get the server's own environment.
  # The tests set variables of this process, so they run one at a time.
  use ExUnit.Case, async: false

  alias Joseph.Command
  alias Joseph.Harness.{ClaudeCode, Tmux}
  alias Joseph.ServerEnv
  alias Joseph.Sessions.Session

  # What the installed service runs with. Every value is made up.
  @server %{
    "SECRET_KEY_BASE" => "made-up-secret-key-base",
    "RELEASE_COOKIE" => "made-up-release-cookie",
    "RELEASE_NODE" => "joseph",
    "RELEASE_TMP" => "/run/joseph/release",
    "RELEASE_SYS_CONFIG" => "/nix/store/joseph/releases/0.1.0/sys",
    "RELEASE_DISTRIBUTION" => "none",
    "DATABASE_PATH" => "/var/lib/joseph/joseph.db",
    "PORT" => "4100",
    "POOL_SIZE" => "5",
    "PHX_SERVER" => "true",
    "PHX_HOST" => "joseph.example",
    "JOSEPH_REPOS" => "joseph=/var/lib/joseph/workspaces/joseph/repo",
    "JOSEPH_VAULT_DIR" => "/var/lib/joseph/vault",
    "JOSEPH_EDITOR_SOCKET" => "/run/joseph-editor/editor.sock",
    "JOSEPH_EDITOR_RESTART_FILE" => "/run/joseph/editor-restart",
    "JOSEPH_URL" => "https://joseph.example",
    # The server's own socket path: an agent gets the one its launcher
    # exports, whatever this says.
    "JOSEPH_MCP_SOCKET" => "/run/joseph/the-servers.sock",
    # A setting nobody has thought of yet.
    "JOSEPH_SOME_LATER_SECRET" => "made-up-later-secret",
    "BINDIR" => "/nix/store/joseph/erts/bin",
    "ROOTDIR" => "/nix/store/joseph",
    "EMU" => "beam",
    "PROGNAME" => "erl",
    "INVOCATION_ID" => "0123456789abcdef0123456789abcdef",
    "JOURNAL_STREAM" => "9:12345",
    "NOTIFY_SOCKET" => "/run/systemd/notify",
    "CREDENTIALS_DIRECTORY" => "/run/credentials/joseph.service",
    "STATE_DIRECTORY" => "/var/lib/joseph",
    "RUNTIME_DIRECTORY" => "/run/joseph"
  }

  # What a task needs: the tools, the toolchains the operator set for
  # tasks, and what the harnesses and gh log in with.
  @task %{
    "HOME" => "/home/worker",
    "LANG" => "C.UTF-8",
    "DOCKER_HOST" => "unix:///run/user/1000/docker.sock",
    "JAVA_HOME" => "/nix/store/jdk",
    "ANDROID_HOME" => "/home/worker/android",
    "PKG_CONFIG_PATH" => "/nix/store/lib/pkgconfig",
    "CODEX_HOME" => "/home/worker/.codex",
    "COPILOT_HOME" => "/home/worker/.copilot",
    "CLAUDE_CONFIG_DIR" => "/home/worker/.claude",
    "GH_TOKEN" => "made-up-gh-token",
    "ANTHROPIC_API_KEY" => "made-up-api-key",
    # A value with lines that look like variables of the server's.
    "NOTES" => "first\nexport JOSEPH_DECOY='x'\nRELEASE_DECOY=y\nlast"
  }

  # What the launcher exports for the agent.
  @agent %{
    "JOSEPH_MCP_TOKEN" => "the-agents-token",
    "JOSEPH_MCP_SOCKET" => "/run/joseph/the-agents.sock",
    "JOSEPH_FILES_DIR" => "/var/lib/joseph/files/the-agent",
    "JOSEPH_FILES_URL" => "https://joseph.example/files/the-agent/"
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-env-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Sets variables of this process for the test, and puts back what was
  # there when it ends.
  defp put_env(env) do
    before = Map.new(env, fn {name, _value} -> {name, System.get_env(name)} end)
    System.put_env(env)

    on_exit(fn ->
      Enum.each(before, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  # `env -0` output as a map. The values of a failing test would be
  # printed, so the tests never run a program with this process's own
  # environment and show what it had.
  defp parse(output) do
    for entry <- String.split(output, <<0>>, trim: true), into: %{} do
      [name, value] = String.split(entry, "=", parts: 2)
      {name, value}
    end
  end

  # What an agent must have, and must not, of `env`: nothing of the
  # server's but what its launcher exported, and all of the task's.
  defp assert_agent_env(env) do
    for {name, _value} <- @server, name not in Map.keys(@agent) do
      refute Map.has_key?(env, name), "the agent has #{name}"
    end

    assert [] ==
             for({name, _} <- env, ServerEnv.own?(name), name not in Map.keys(@agent), do: name)

    for {name, value} <- @agent, do: assert(env[name] == value)
    for {name, value} <- @task, do: assert(env[name] == value)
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

  describe "own?/1" do
    test "the secrets, the settings, the release's and the unit's variables are the server's" do
      for name <- Map.keys(@server), do: assert(ServerEnv.own?(name), name)
      for name <- ServerEnv.secrets(), do: assert(ServerEnv.own?(name), name)
    end

    test "what a task needs is not" do
      for name <- ["PATH", "USER", "TERM", "TMUX", "SSH_AUTH_SOCK" | Map.keys(@task)] do
        refute ServerEnv.own?(name), name
      end
    end
  end

  describe "forget_secrets/0" do
    test "deletes the secrets from this process's environment and nothing else" do
      put_env(Map.take(@server, ["SECRET_KEY_BASE", "RELEASE_COOKIE", "PORT"]))

      ServerEnv.forget_secrets()

      assert System.get_env("SECRET_KEY_BASE") == nil
      assert System.get_env("RELEASE_COOKIE") == nil
      assert System.get_env("PORT") == "4100"
    end
  end

  describe "child/1" do
    test "removes what is the server's and keeps what the caller sets" do
      put_env(Map.merge(@server, @task))

      env = ServerEnv.child([{"JOSEPH_MCP_TOKEN", "mine"}, {"PORT", "4999"}, {"OTHER", "1"}])

      for {name, _} <- @server, name != "PORT", do: assert({name, nil} in env)
      for {name, _} <- @task, do: refute(List.keymember?(env, name, 0))
      assert {"PORT", "4999"} in env
      refute {"PORT", nil} in env
      assert {"JOSEPH_MCP_TOKEN", "mine"} in env
      assert {"OTHER", "1"} in env
    end

    test "port/1 is the same for a port" do
      put_env(%{"SECRET_KEY_BASE" => "made-up"})

      env = ServerEnv.port([{"CODEX_HOME", "/home/worker/.codex"}])

      assert {~c"SECRET_KEY_BASE", false} in env
      assert {~c"CODEX_HOME", ~c"/home/worker/.codex"} in env
    end
  end

  describe "the launcher" do
    # The launcher is run as an agent's is, under each shell there is,
    # with exactly the environment given: `env -i` first, so nothing of
    # this process's reaches it.
    for shell <- ["sh", "dash", "bash"] do
      @tag shell: shell
      test "under #{shell} it removes the server's variables and keeps the task's",
           %{dir: dir, shell: shell} do
        if program = System.find_executable(shell) do
          [_sh, path] = Tmux.launcher(dir, ["env", "-0"], @agent)

          given =
            for {name, value} <-
                  @server |> Map.merge(@task) |> Map.put("PATH", System.get_env("PATH")),
                do: "#{name}=#{value}"

          assert {output, 0} = System.cmd("env", ["-i"] ++ given ++ [program, path])
          assert_agent_env(parse(output))
        end
      end
    end

    test "it unsets the secrets by name before anything is found by its beginning", %{dir: dir} do
      [_sh, path] = Tmux.launcher(dir, ["true"], @agent)
      script = File.read!(path)

      for name <- ServerEnv.secrets() do
        assert script =~ ~r/^unset .*\b#{name}\b/m
      end

      {exports, _} = :binary.match(script, "export JOSEPH_MCP_TOKEN=")
      {strip, _} = :binary.match(script, "unset ")
      assert strip < exports
    end
  end

  describe "Joseph.Command.run/3" do
    test "runs a program without the server's variables" do
      put_env(Map.merge(@server, @task))

      {output, 0} = Command.run("sh", ["-c", "env -0"], timeout: 5_000)
      env = parse(output)

      for {name, _} <- @server, do: refute(Map.has_key?(env, name), name)
      for {name, value} <- @task, do: assert(env[name] == value)
    end

    test "keeps a variable the caller sets, and so does the fallback with no timeout program" do
      put_env(@server)

      for guard <- [true, false] do
        {output, 0} =
          Command.run("sh", ["-c", "env -0"],
            timeout: 5_000,
            guard: guard,
            env: [{"JOSEPH_MCP_SOCKET", "/tmp/mine.sock"}]
          )

        env = parse(output)
        assert env["JOSEPH_MCP_SOCKET"] == "/tmp/mine.sock"
        refute Map.has_key?(env, "SECRET_KEY_BASE")
        refute Map.has_key?(env, "DATABASE_PATH")
      end
    end
  end

  describe "in tmux" do
    @describetag :tmux

    # A tmux server of the test's own, so that what it is made to hold
    # reaches no other test's sessions.
    setup %{dir: dir} do
      socket = "joseph-test-env-#{System.unique_integer([:positive])}"
      before = Application.get_env(:joseph, Tmux, [])
      Application.put_env(:joseph, Tmux, Keyword.put(before, :socket, socket))
      session = %Session{id: Ecto.UUID.generate()}

      on_exit(fn ->
        System.cmd(Tmux.executable(), ["-L", socket, "kill-server"], stderr_to_stdout: true)
        Application.put_env(:joseph, Tmux, before)
        File.rm_rf!(Path.join(Joseph.Paths.get(:runtime), session.id))
      end)

      %{socket: socket, session: session, cwd: dir}
    end

    # With nothing of this process's environment but the path and where
    # tmux keeps its sockets.
    defp bare do
      for name <- ["PATH", "TMUX_TMPDIR"], value = System.get_env(name), do: "#{name}=#{value}"
    end

    defp tmux(socket, args) do
      System.cmd("env", ["-i"] ++ bare() ++ [Tmux.executable(), "-L", socket | args],
        stderr_to_stdout: true
      )
    end

    defp global_names(socket) do
      {output, 0} = tmux(socket, ["show-environment", "-g"])

      for line <- String.split(output, "\n", trim: true),
          [name, _] <- [String.split(line, "=", parts: 2)],
          do: name
    end

    # A tmux server as an earlier release left it: started with the
    # server's whole environment, and so keeping it for every session.
    defp tmux_holding(socket, env) do
      given = for {name, value} <- env, do: "#{name}=#{value}"

      {_, 0} =
        System.cmd(
          "env",
          ["-i"] ++
            bare() ++
            given ++
            [Tmux.executable(), "-L", socket, "new-session", "-d", "-s", "holder", "sleep", "600"]
        )

      for {name, _} <- env, do: assert(name in global_names(socket))
    end

    test "a tmux server the server starts does not keep the server's variables",
         %{socket: socket, session: session, cwd: cwd} do
      put_env(Map.merge(@server, @task))

      :ok = Tmux.start(session, ["sleep", "600"], cwd)

      names = global_names(socket)
      for {name, _} <- @server, do: refute(name in names, name)
      for {name, _} <- @task, do: assert(name in names, name)
    end

    test "an agent started in a tmux server that keeps them does not get them",
         %{socket: socket, session: session, cwd: cwd, dir: dir} do
      tmux_holding(socket, Map.merge(@server, @task))

      out = Path.join(dir, "env")
      script = ~s(env -0 > "$1.part" && mv "$1.part" "$1"; sleep 600)
      argv = Tmux.launcher(dir, ["sh", "-c", script, "sh", out], @agent)
      :ok = Tmux.start(session, argv, cwd)

      assert wait_for(fn -> File.exists?(out) end)
      assert_agent_env(parse(File.read!(out)))
    end

    test "a worker Claude Code is started for does not get them",
         %{socket: socket, session: session, cwd: cwd, dir: dir} do
      tmux_holding(socket, Map.merge(@server, @task))

      command = Path.join(dir, "claude")

      File.write!(command, """
      #!/bin/sh
      env -0 > "$OUT/env.part" && mv "$OUT/env.part" "$OUT/env"
      exec sleep 600
      """)

      File.chmod!(command, 0o755)
      before = Application.get_env(:joseph, ClaudeCode)

      Application.put_env(:joseph, ClaudeCode,
        command: command,
        config_file: Path.join(dir, "claude.json")
      )

      on_exit(fn ->
        if before,
          do: Application.put_env(:joseph, ClaudeCode, before),
          else: Application.delete_env(:joseph, ClaudeCode)
      end)

      runtime = Path.join(dir, "runtime")
      File.mkdir_p!(runtime)

      context = %{
        cwd: cwd,
        trust_dir: dir,
        runtime_dir: runtime,
        env: Map.put(@agent, "OUT", dir),
        cli: "/opt/joseph/bin/joseph",
        instructions: "Be a worker."
      }

      assert {:ok, _native_id} = ClaudeCode.start(session, "Do the task.", context)

      out = Path.join(dir, "env")
      assert wait_for(fn -> File.exists?(out) end)
      assert_agent_env(parse(File.read!(out)))
    end

    test "scrub/0 takes them out of what a running tmux server keeps", %{socket: socket} do
      tmux_holding(socket, Map.merge(@server, @task))

      removed = Tmux.scrub()

      # A line of NOTES looks like a variable of the server's. tmux has
      # none of that name, so asking it to remove one changes nothing.
      decoy = ["RELEASE_DECOY"]
      assert Enum.sort(removed -- decoy) == Enum.sort(Map.keys(@server))
      names = global_names(socket)
      for {name, _} <- @server, do: refute(name in names, name)
      for {name, _} <- @task, do: assert(name in names, name)

      assert Tmux.scrub() == decoy
    end

    test "scrub/0 starts no tmux server", %{socket: socket} do
      assert Tmux.scrub() == []
      assert {_, status} = tmux(socket, ["has-session"])
      assert status != 0
    end
  end

  describe "the names" do
    # A setting the server reads is kept from agents only if its name is
    # one `own?/1` knows. These read the code for the names, so that a
    # new one with a name of another kind fails here and gets decided:
    # the server's own, or shared with what it starts.

    # Read by the server and meant for what it starts as well: where a
    # harness keeps its login, and the standard folders.
    @shared ~w(
      CLAUDE_CONFIG_DIR CODEX_HOME COPILOT_HOME COPILOT_CUSTOM_INSTRUCTIONS_DIRS
      XDG_RUNTIME_DIR XDG_DATA_HOME XDG_CONFIG_HOME
      MIX_ESBUILD_PATH MIX_TAILWIND_PATH
    )

    test "every variable the code reads by name is the server's own or shared on purpose" do
      files =
        Path.wildcard("lib/**/*.ex") ++
          ~w(config/config.exs config/dev.exs config/prod.exs config/runtime.exs)

      names =
        for file <- files,
            [_, name] <-
              Regex.scan(
                ~r/System\.(?:get_env|fetch_env!?)\(\s*"([A-Za-z0-9_]+)"/,
                File.read!(file)
              ),
            uniq: true,
            do: name

      assert "SECRET_KEY_BASE" in names
      assert "JOSEPH_MCP_SOCKET" in names

      # The commented example in config/runtime.exs.
      names = names -- ~w(SOME_APP_SSL_KEY_PATH SOME_APP_SSL_CERT_PATH)

      assert [] == Enum.reject(names, &(ServerEnv.own?(&1) or &1 in @shared))
    end

    test "every variable the NixOS module sets for the server is the server's own" do
      module = File.read!("nix/module.nix")

      names =
        for [_, name] <- Regex.scan(~r/^\s+([A-Z][A-Z0-9_]+) = /m, module), uniq: true, do: name

      assert "DATABASE_PATH" in names
      assert "JOSEPH_EDITOR_SOCKET" in names

      # The locale is for agents too.
      assert [] == Enum.reject(names -- ["LANG"], &ServerEnv.own?/1)

      # What the start script exports besides: the two secrets, and the
      # path, which agents are meant to share.
      assert module =~ "export SECRET_KEY_BASE RELEASE_COOKIE"
    end
  end
end
