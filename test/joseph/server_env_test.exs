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
    "JOSEPH_EDITOR_PREFERENCES_DIR" => "/var/lib/joseph/editor/preferences",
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
    "RUNTIME_DIRECTORY" => "/run/joseph",
    "MAINPIDFDID" => "4242",
    "MANAGERPIDFDID" => "4243",
    "LISTEN_PIDFDID" => "4244",
    "DEBUG_INVOCATION" => "1",
    "MEMORY_PRESSURE_WATCH" => "/sys/fs/cgroup/system.slice/joseph.service/memory.pressure",
    "MEMORY_PRESSURE_WRITE" => "c29tZSBtYWRlLXVwIHRocmVzaG9sZA==",
    "IO_PRESSURE_WATCH" => "/sys/fs/cgroup/system.slice/joseph.service/io.pressure",
    "IO_PRESSURE_WRITE" => "c29tZSBvdGhlciB0aHJlc2hvbGQ="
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

    # Written out from systemd.exec(5) of systemd 262.2, "Environment
    # Variables in Spawned Processes", and not from this module, so that a
    # name both lists leave out is found. The rest of that section is for
    # agents too: PATH, LANG, USER, LOGNAME, HOME, SHELL, XDG_RUNTIME_DIR,
    # TMPDIR and TERM, and REMOTE_ADDR, REMOTE_PORT and SO_COOKIE, which
    # only a unit started for one connection is given. The server-env
    # flake check reads the same section from the pinned systemd.
    test "every variable systemd gives the server's process of its own is the server's" do
      systemd = ~w(
        INVOCATION_ID RUNTIME_DIRECTORY STATE_DIRECTORY CACHE_DIRECTORY LOGS_DIRECTORY
        CONFIGURATION_DIRECTORY CREDENTIALS_DIRECTORY MAINPID MAINPIDFDID MANAGERPID
        MANAGERPIDFDID LISTEN_FDS LISTEN_PID LISTEN_PIDFDID LISTEN_FDNAMES NOTIFY_SOCKET
        WATCHDOG_PID WATCHDOG_USEC SYSTEMD_EXEC_PID LOG_NAMESPACE JOURNAL_STREAM
        SERVICE_RESULT EXIT_CODE EXIT_STATUS MONITOR_SERVICE_RESULT MONITOR_EXIT_CODE
        MONITOR_EXIT_STATUS MONITOR_INVOCATION_ID MONITOR_UNIT PIDFILE TRIGGER_UNIT
        TRIGGER_PATH TRIGGER_TIMER_REALTIME_USEC TRIGGER_TIMER_MONOTONIC_USEC
        MEMORY_PRESSURE_WATCH MEMORY_PRESSURE_WRITE CPU_PRESSURE_WATCH CPU_PRESSURE_WRITE
        IO_PRESSURE_WATCH IO_PRESSURE_WRITE FDSTORE DEBUG_INVOCATION
      )

      assert [] == Enum.reject(systemd, &ServerEnv.own?/1)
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

    test "removes a name of the server's that is not a shell identifier" do
      put_env(%{"JOSEPH_A-B" => "made-up", "RELEASE_X.Y" => "made-up"})

      {output, 0} = System.cmd("env", ["-0"], env: ServerEnv.child())
      env = parse(output)

      refute Map.has_key?(env, "JOSEPH_A-B")
      refute Map.has_key?(env, "RELEASE_X.Y")
    end

    # A credential the server's unit has under a name of no namespace of
    # the server's, such as a library's, is kept from what it starts once
    # the operator names it.
    test "removes the names the operator made the server's alone" do
      put_env(%{
        "JOSEPH_SERVER_ONLY_ENV" => "SERVICE_API_TOKEN, OTHER_SECRET",
        "SERVICE_API_TOKEN" => "made-up-token",
        "OTHER_SECRET" => "made-up-other",
        "DOCKER_HOST" => "unix:///made/up.sock"
      })

      env = ServerEnv.child()

      assert {"SERVICE_API_TOKEN", nil} in env
      assert {"OTHER_SECRET", nil} in env
      assert {"JOSEPH_SERVER_ONLY_ENV", nil} in env
      refute List.keymember?(env, "DOCKER_HOST", 0)
      assert ServerEnv.own?("SERVICE_API_TOKEN")
      refute ServerEnv.own?("DOCKER_HOST")
    end

    # A git setting that carries the server's credential, such as an
    # http.extraHeader, is not copied into a Copilot or OpenCode worker's
    # git environment once the operator makes its variables the server's.
    test "the git settings of names the operator made the server's are not passed on" do
      put_env(%{"JOSEPH_SERVER_ONLY_ENV" => "GIT_CONFIG_KEY_0,GIT_CONFIG_VALUE_0"})

      server = %{
        "GIT_CONFIG_COUNT" => "2",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: Bearer made-up",
        "GIT_CONFIG_KEY_1" => "user.name",
        "GIT_CONFIG_VALUE_1" => "Server"
      }

      assert Joseph.Harness.Copilot.git_hooks_env("/h", server) == %{
               "GIT_CONFIG_COUNT" => "2",
               "GIT_CONFIG_KEY_0" => "user.name",
               "GIT_CONFIG_VALUE_0" => "Server",
               "GIT_CONFIG_KEY_1" => "core.hooksPath",
               "GIT_CONFIG_VALUE_1" => "/h"
             }
    end

    # Git exits with 128 when a numbered variable is missing, so taking
    # out only the ones listed would stop git in everything the server
    # starts.
    test "git still runs, without the private setting, whichever of its names is listed" do
      private = %{
        "GIT_CONFIG_COUNT" => "3",
        "GIT_CONFIG_KEY_0" => "user.name",
        "GIT_CONFIG_VALUE_0" => "Server",
        "GIT_CONFIG_KEY_1" => "http.extraHeader",
        "GIT_CONFIG_VALUE_1" => "Authorization: Bearer made-up",
        "GIT_CONFIG_KEY_2" => "user.email",
        "GIT_CONFIG_VALUE_2" => "server@example.com"
      }

      put_env(private)

      for {listed, kept} <- [
            {"GIT_CONFIG_VALUE_1", ["user.name=Server", "user.email=server@example.com"]},
            {"GIT_CONFIG_KEY_1", ["user.name=Server", "user.email=server@example.com"]},
            {"GIT_CONFIG_COUNT", []}
          ] do
        put_env(%{"JOSEPH_SERVER_ONLY_ENV" => listed})

        assert {output, 0} =
                 Command.run("git", ["config", "--list", "--show-scope"], timeout: 5_000)

        given = for "command\t" <> setting <- String.split(output, "\n", trim: true), do: setting
        assert given == kept, "with #{listed} listed"

        assert {env, 0} = System.cmd("env", ["-0"], env: ServerEnv.child())
        refute env =~ "made-up"
      end
    end

    test "git settings the caller numbers itself are the only ones" do
      put_env(%{
        "JOSEPH_SERVER_ONLY_ENV" => "GIT_CONFIG_VALUE_0",
        "GIT_CONFIG_COUNT" => "2",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "made-up",
        "GIT_CONFIG_KEY_1" => "user.name",
        "GIT_CONFIG_VALUE_1" => "Server"
      })

      given = %{
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "core.hooksPath",
        "GIT_CONFIG_VALUE_0" => "/h"
      }

      assert {output, 0} = System.cmd("env", ["-0"], env: ServerEnv.child(given))
      assert output |> parse() |> Map.filter(fn {name, _} -> ServerEnv.git?(name) end) == given
    end

    test "git settings are left as they are when none is listed" do
      put_env(%{
        "JOSEPH_SERVER_ONLY_ENV" => "SERVICE_API_TOKEN",
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "user.name",
        "GIT_CONFIG_VALUE_0" => "Server"
      })

      refute Enum.any?(ServerEnv.child(), fn {name, _} -> ServerEnv.git?(name) end)
    end

    test "port/1 is the same for a port" do
      put_env(%{"SECRET_KEY_BASE" => "made-up"})

      env = ServerEnv.port([{"CODEX_HOME", "/home/worker/.codex"}])

      assert {~c"SECRET_KEY_BASE", false} in env
      assert {~c"CODEX_HOME", ~c"/home/worker/.codex"} in env
    end
  end

  describe "the launcher" do
    # The launcher is run as an agent's is, under each shell it may
    # meet, with exactly the environment given: `env -i` first, so
    # nothing of this process's reaches it. A shell that is not on the
    # path is skipped, saying so; `nix shell nixpkgs#dash
    # nixpkgs#busybox` gives the two that NixOS lacks.
    for {name, argv} <- [
          {"sh", ["sh"]},
          {"dash", ["dash"]},
          {"busybox ash", ["busybox", "sh"]},
          {"bash", ["bash"]}
        ] do
      @argv argv
      program = System.find_executable(hd(argv))
      if !program, do: @tag(skip: "#{hd(argv)} is not on the PATH")

      test "under #{name} it removes the server's variables and keeps the task's", %{dir: dir} do
        [shell | args] = @argv
        [_sh, path] = Tmux.launcher(dir, ["env", "-0"], @agent)

        given =
          for {name, value} <-
                @server |> Map.merge(@task) |> Map.put("PATH", System.get_env("PATH")),
              do: "#{name}=#{value}"

        assert {output, 0} =
                 System.cmd(
                   "env",
                   ["-i"] ++ given ++ [System.find_executable(shell)] ++ args ++ [path]
                 )

        assert_agent_env(parse(output))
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

    # So that the `rm` the launcher runs, a program of its own, does not
    # get the server's variables either.
    test "it removes itself only once the server's variables are gone", %{dir: dir} do
      [_sh, path] = Tmux.launcher(dir, ["true"], @agent)
      script = File.read!(path)

      {strip, _} = :binary.match(script, "joseph_own=")
      {rm, _} = :binary.match(script, "rm -f")
      {last_unset, _} = script |> :binary.matches("unset ") |> List.last()
      assert strip < rm and last_unset < rm
    end

    test "it unsets the names the operator made the server's alone", %{dir: dir} do
      put_env(%{"JOSEPH_SERVER_ONLY_ENV" => "SERVICE_API_TOKEN"})
      [sh, path] = Tmux.launcher(dir, ["env", "-0"], @agent)

      assert {output, 0} =
               System.cmd("env", [
                 "-i",
                 "PATH=#{System.get_env("PATH")}",
                 "SERVICE_API_TOKEN=made-up-token",
                 "DOCKER_HOST=unix:///made/up.sock",
                 sh,
                 path
               ])

      env = parse(output)
      refute Map.has_key?(env, "SERVICE_API_TOKEN")
      assert env["DOCKER_HOST"] == "unix:///made/up.sock"
    end

    test "it numbers git's settings afresh when one is the server's alone", %{dir: dir} do
      settings = %{
        "GIT_CONFIG_COUNT" => "2",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: Bearer made-up",
        "GIT_CONFIG_KEY_1" => "user.name",
        "GIT_CONFIG_VALUE_1" => "Server"
      }

      put_env(Map.put(settings, "JOSEPH_SERVER_ONLY_ENV", "GIT_CONFIG_VALUE_0"))
      # What tmux kept of them, in the environment the launcher starts in.
      kept = for {name, value} <- settings, do: "#{name}=#{value}"

      run = fn argv ->
        System.cmd("env", ["-i", "PATH=#{System.get_env("PATH")}"] ++ kept ++ argv)
      end

      assert {output, 0} = run.(Tmux.launcher(dir, ["env", "-0"], @agent))

      assert output |> parse() |> Map.filter(fn {name, _} -> ServerEnv.git?(name) end) == %{
               "GIT_CONFIG_COUNT" => "1",
               "GIT_CONFIG_KEY_0" => "user.name",
               "GIT_CONFIG_VALUE_0" => "Server"
             }

      hooks = Joseph.Harness.Copilot.git_hooks_env("/h")
      assert {output, 0} = run.(Tmux.launcher(dir, ["env", "-0"], Map.merge(@agent, hooks)))
      assert output |> parse() |> Map.filter(fn {name, _} -> ServerEnv.git?(name) end) == hooks
    end

    test "it keeps a name that only looks like one of git's settings", %{dir: dir} do
      put_env(%{"JOSEPH_SERVER_ONLY_ENV" => "GIT_CONFIG_VALUE_0"})

      assert {output, 0} =
               System.cmd(
                 "env",
                 [
                   "-i",
                   "PATH=#{System.get_env("PATH")}",
                   "GIT_CONFIG_VALUE_0=made-up",
                   "GIT_CONFIG_VALUE_1_BACKUP=for-the-task",
                   "GIT_CONFIG_KEY_X=for-the-task"
                 ] ++ Tmux.launcher(dir, ["env", "-0"], @agent)
               )

      env = parse(output)
      refute Map.has_key?(env, "GIT_CONFIG_VALUE_0")
      assert env["GIT_CONFIG_VALUE_1_BACKUP"] == "for-the-task"
      assert env["GIT_CONFIG_KEY_X"] == "for-the-task"
    end

    # The token would stay on disk for the agent's life: the launcher
    # runs nothing when it cannot remove itself.
    test "it runs nothing when it cannot remove itself", %{dir: dir} do
      runtime = Path.join(dir, "runtime")
      File.mkdir_p!(runtime)
      marker = Path.join(dir, "ran")
      [sh, path] = Tmux.launcher(runtime, ["touch", marker], @agent)
      File.chmod!(runtime, 0o500)
      on_exit(fn -> File.chmod(runtime, 0o700) end)

      assert {_, status} =
               System.cmd("env", ["-i", "PATH=#{System.get_env("PATH")}", sh, path],
                 stderr_to_stdout: true
               )

      assert status != 0
      refute File.exists?(marker)
    end

    test "it removes itself when it runs", %{dir: dir} do
      [sh, path] = Tmux.launcher(dir, ["true"], @agent)

      assert {_, 0} = System.cmd("env", ["-i", "PATH=#{System.get_env("PATH")}", sh, path])
      refute File.exists?(path)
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
      assert {"0\n", 0} = tmux(socket, ["show-options", "-sv", "message-limit"])
    end

    # tmux logs each command it runs with its arguments, and any agent can
    # read that log.
    test "starting an agent turns off the message log of a tmux server that has one, and empties it",
         %{socket: socket, session: session, cwd: cwd} do
      tmux_holding(socket, @task)
      {_, 0} = tmux(socket, ["set-environment", "-g", "LATER_PRIVATE", "made-up-value"])
      assert {logged, 0} = tmux(socket, ["show-messages"])
      assert logged =~ "made-up-value"
      holder = ["display-message", "-p", "-t", "holder", "\#{pane_pid}"]
      {pid, 0} = tmux(socket, holder)

      :ok = Tmux.start(session, ["sleep", "600"], cwd)

      assert {"0\n", 0} = tmux(socket, ["show-options", "-sv", "message-limit"])
      # A log that is only hidden would show again.
      {_, 0} = tmux(socket, ["set-option", "-s", "message-limit", "1000"])
      {logged, 0} = tmux(socket, ["show-messages"])
      refute logged =~ "made-up-value"
      assert {^pid, 0} = tmux(socket, holder)
    end

    test "an agent starts when tmux refuses to turn off its message log, with a warning",
         %{session: session, cwd: cwd} do
      # tmux with an option it does not have in place of the real one.
      wrapper = Path.join(cwd, "refusing-tmux")

      File.write!(wrapper, """
      #!/bin/sh
      for arg; do
        shift
        [ "$arg" = message-limit ] && arg=no-such-option
        set -- "$@" "$arg"
      done
      exec "#{System.find_executable("tmux")}" "$@"
      """)

      File.chmod!(wrapper, 0o755)
      config = Application.get_env(:joseph, Tmux)
      Application.put_env(:joseph, Tmux, Keyword.put(config, :command, wrapper))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Tmux.start(session, ["sleep", "600"], cwd)
        end)

      assert Tmux.alive?(session)
      assert log =~ "did not turn off its message log"
      # Nothing of what tmux was given or answered.
      refute log =~ "no-such-option"
      refute log =~ cwd
    end

    # What a scrub cannot reach, found so that the boot can say so: the
    # tmux server's process and an agent from before keep the variables.
    test "holders/1 names the processes that still hold them, and no clean agent",
         %{socket: socket, session: session, cwd: cwd, dir: dir} do
      tmux_holding(socket, Map.merge(@server, @task))
      assert {:ok, _} = Tmux.scrub()

      out = Path.join(dir, "started")
      script = ~s(touch "$1"; exec sleep 600)
      argv = Tmux.launcher(dir, ["sh", "-c", script, "sh", out], @agent)
      :ok = Tmux.start(session, argv, cwd)
      assert wait_for(fn -> File.exists?(out) end)

      assert {:ok, holders, []} = Tmux.holders()
      by_session = Map.new(holders, &{&1.session, &1})

      assert %{names: server_names} = by_session[nil]
      assert %{names: holder_names} = by_session["holder"]
      refute Map.has_key?(by_session, Tmux.name(session))

      for names <- [server_names, holder_names],
          {name, _} <- @server,
          name != "JOSEPH_MCP_SOCKET" do
        assert name in names, name
      end

      for names <- [server_names, holder_names], {name, _} <- @task do
        refute name in names, name
      end
    end

    # What an agent starts outlives it, and tmux with it. A program is
    # told by a value the server has now: one with a setting of its own
    # under such a name, as a project's development server has, is not.
    test "holders/1 names what an agent left running, by the server's values",
         %{socket: socket, dir: dir} do
      put_env(%{"JOSEPH_SOME_LATER_SECRET" => "made-up-later-secret"})
      tmux_holding(socket, %{"JOSEPH_SOME_LATER_SECRET" => "made-up-later-secret"})

      # Beside the agent, not under it: `setsid -f` gives it to init.
      left = fn name, value ->
        path = Path.join(dir, name)
        script = ~s(setsid -f sh -c 'echo $$ > "$1"; exec sleep 600' sh "$1"; exec sleep 600)
        env = if value, do: ["env", "JOSEPH_SOME_LATER_SECRET=#{value}"], else: []
        argv = env ++ ["sh", "-c", script, "sh", path]
        {_, 0} = tmux(socket, ["new-session", "-d", "-s", name] ++ argv)

        pid =
          wait_for(fn ->
            with {:ok, pid} <- File.read(path),
                 {n, _} <- Integer.parse(pid),
                 do: n,
                 else: (_ -> nil)
          end)

        on_exit(fn -> System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true) end)
        pid
      end

      daemon = left.("left", nil)
      own = left.("own", "a-value-of-its-own")
      {_, 0} = tmux(socket, ["kill-session", "-t", "left"])

      assert {:ok, holders, []} = Tmux.holders()

      assert %{kind: :program, session: nil, names: ["JOSEPH_SOME_LATER_SECRET"]} =
               Enum.find(holders, &(&1.pid == daemon))

      refute Enum.find(holders, &(&1.pid == own))

      assert Joseph.Application.holders_text(holders) =~
               "a program an agent left running (#{daemon})"

      # It is still there, and still found, once tmux is gone.
      {_, 0} = tmux(socket, ["kill-server"])
      assert wait_for(fn -> match?({:ok, [%{pid: ^daemon}], _}, Tmux.holders()) end)
    end

    # A private setting for git is known by its key and value together,
    # under whatever number the program has it, even when the operator
    # listed only its key, and a cookie by either of the server's: the one
    # it runs with and the one its state directory keeps, which a server
    # from before ran with whether distribution was on or not.
    test "holders/1 names a program left with a private git setting or a cookie",
         %{socket: socket, dir: dir} do
      File.write!(Path.join(dir, "release_cookie"), "made-up-kept-cookie-of-before\n")

      put_env(%{
        "JOSEPH_SERVER_ONLY_ENV" => "GIT_CONFIG_KEY_0",
        "GIT_CONFIG_COUNT" => "2",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: Bearer made-up-git-token",
        "GIT_CONFIG_KEY_1" => "user.name",
        "GIT_CONFIG_VALUE_1" => "someone-made-up",
        "RELEASE_COOKIE" => "made-up-cookie-of-now",
        "STATE_DIRECTORY" => dir
      })

      left = fn name, env ->
        path = Path.join(dir, name)
        script = ~s(setsid -f sh -c 'echo $$ > "$1"; exec sleep 600' sh "$1"; exec sleep 600)
        argv = ["env" | env] ++ ["sh", "-c", script, "sh", path]
        {_, 0} = tmux(socket, ["new-session", "-d", "-s", name] ++ argv)

        pid =
          wait_for(fn ->
            with {:ok, pid} <- File.read(path),
                 {n, _} <- Integer.parse(pid),
                 do: n,
                 else: (_ -> nil)
          end)

        on_exit(fn -> System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true) end)
        {_, 0} = tmux(socket, ["kill-session", "-t", name])
        pid
      end

      # The private setting as git is passed it by a later process, after
      # the one that is passed on.
      git =
        left.("git", [
          "GIT_CONFIG_COUNT=2",
          "GIT_CONFIG_KEY_0=user.name",
          "GIT_CONFIG_VALUE_0=someone-made-up",
          "GIT_CONFIG_KEY_1=http.extraHeader",
          "GIT_CONFIG_VALUE_1=Authorization: Bearer made-up-git-token"
        ])

      now = left.("now", ["RELEASE_COOKIE=made-up-cookie-of-now"])
      before = left.("before", ["RELEASE_COOKIE=made-up-kept-cookie-of-before"])

      clean =
        left.("clean", [
          "GIT_CONFIG_COUNT=1",
          "GIT_CONFIG_KEY_0=user.name",
          "GIT_CONFIG_VALUE_0=someone-made-up",
          "RELEASE_COOKIE=a-cookie-of-its-own-entirely"
        ])

      assert {:ok, holders, []} = Tmux.holders()
      names = Map.new(holders, &{&1.pid, &1.names})

      assert names[git] == ["GIT_CONFIG_VALUE_1"]
      assert names[now] == ["RELEASE_COOKIE"]
      assert names[before] == ["RELEASE_COOKIE"]
      refute Map.has_key?(names, clean)
    end

    test "holders/1 finds tmux's own process when it has no sessions", %{socket: socket} do
      env = ["-i", "JOSEPH_SOME_SETTING=made-up"] ++ bare()
      args = [Tmux.executable(), "-L", socket, "-f", "/dev/null"]

      {_, 0} =
        System.cmd("env", env ++ args ++ ["start-server", ";", "set", "-g", "exit-empty", "off"])

      assert {:ok, [%{kind: :tmux, names: ["JOSEPH_SOME_SETTING"]}], []} = Tmux.holders()
    end

    test "holders/1 finds nothing when tmux is not running" do
      assert {:ok, [], []} = Tmux.holders()
    end

    test "a launcher that cannot remove itself fails the start and leaves no token",
         %{session: session, cwd: cwd, dir: dir} do
      runtime = Path.join(dir, "runtime")
      File.mkdir_p!(runtime)
      marker = Path.join(dir, "ran")
      [_sh, path] = argv = Tmux.launcher(runtime, ["touch", marker], @agent)
      File.chmod!(runtime, 0o500)
      on_exit(fn -> File.chmod(runtime, 0o700) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Tmux.start(session, argv, cwd) == {:error, :launcher_left}
        end)

      assert log =~ "did not remove itself"
      refute File.exists?(marker)
      # It cannot be removed, so it was emptied.
      assert File.read!(path) == ""
    end

    # Something put at the launcher's name is not what the server wrote,
    # and emptying it could erase a file of the user's.
    test "a launcher that was replaced by a link is not followed when it is emptied",
         %{session: session, cwd: cwd, dir: dir} do
      runtime = Path.join(dir, "runtime")
      File.mkdir_p!(runtime)
      other = Path.join(dir, "other")
      File.write!(other, "# someone else's file\n")
      [_sh, path] = argv = Tmux.launcher(runtime, ["true"], @agent)
      File.rm!(path)
      File.ln_s!(other, path)
      File.chmod!(runtime, 0o500)
      on_exit(fn -> File.chmod(runtime, 0o700) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Tmux.start(session, argv, cwd) == {:error, :launcher_left}
        end)

      assert log =~ "delete it by hand"
      assert File.read!(other) == "# someone else's file\n"
    end

    # A folder that cannot be looked into says nothing of the launcher.
    test "a launcher that cannot be looked for is not taken to have run",
         %{session: session, cwd: cwd, dir: dir} do
      runtime = Path.join(dir, "runtime")
      File.mkdir_p!(runtime)
      argv = Tmux.launcher(runtime, ["true"], @agent)
      File.chmod!(runtime, 0o000)
      on_exit(fn -> File.chmod(runtime, 0o700) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Tmux.start(session, argv, cwd) == {:error, :launcher_left}
        end)

      assert log =~ "delete it by hand"
      refute log =~ @agent["JOSEPH_MCP_TOKEN"]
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
        instructions: "Be a worker.",
        connectors: {:ok, []}
      }

      assert {:ok, _native_id} = ClaudeCode.start(session, "Do the task.", context)

      out = Path.join(dir, "env")
      assert wait_for(fn -> File.exists?(out) end)
      assert_agent_env(parse(File.read!(out)))
    end

    test "scrub/0 takes them out of what a running tmux server keeps", %{socket: socket} do
      tmux_holding(socket, Map.merge(@server, @task))

      assert {:ok, removed} = Tmux.scrub()

      # A line of NOTES looks like a variable of the server's. tmux has
      # none of that name, so asking it to remove one changes nothing.
      decoy = ["RELEASE_DECOY"]
      assert Enum.sort(removed -- decoy) == Enum.sort(Map.keys(@server))
      names = global_names(socket)
      for {name, _} <- @server, do: refute(name in names, name)
      for {name, _} <- @task, do: assert(name in names, name)

      assert Tmux.scrub() == {:ok, decoy}
    end

    test "scrub/0 takes them out of what tmux keeps for one session", %{socket: socket} do
      tmux_holding(socket, @task)
      {_, 0} = tmux(socket, ["set-environment", "-t", "holder", "SECRET_KEY_BASE", "made-up"])

      assert {:ok, removed} = Tmux.scrub()
      assert "SECRET_KEY_BASE" in removed
      {output, 0} = tmux(socket, ["show-environment", "-t", "holder"])
      refute output =~ "SECRET_KEY_BASE="
    end

    test "scrub/0 takes git's whole set when one of it is the server's alone", %{socket: socket} do
      put_env(%{"JOSEPH_SERVER_ONLY_ENV" => "GIT_CONFIG_VALUE_0"})

      tmux_holding(socket, %{
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "made-up"
      })

      assert {:ok, removed} = Tmux.scrub()
      assert Enum.sort(removed) == ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)
    end

    # A shell cannot unset these, so this is what takes them away.
    test "scrub/0 takes out a name of the server's that is not a shell identifier",
         %{socket: socket} do
      tmux_holding(socket, %{"JOSEPH_A-B" => "made-up", "RELEASE_X.Y" => "made-up"})

      assert {:ok, removed} = Tmux.scrub()
      assert Enum.sort(removed) == ["JOSEPH_A-B", "RELEASE_X.Y"]
      refute "JOSEPH_A-B" in global_names(socket)
      refute "RELEASE_X.Y" in global_names(socket)
    end

    test "scrub/0 starts no tmux server", %{socket: socket} do
      assert Tmux.scrub() == {:ok, []}
      assert {_, status} = tmux(socket, ["has-session"])
      assert status != 0
    end

    # A tmux server that is stopped accepts the connection and never
    # answers. The boot runs the scrub in a task of its own as well.
    test "scrub/1 gives up on a tmux server that does not answer", %{socket: socket} do
      tmux_holding(socket, %{"JOSEPH_SOME_SETTING" => "made-up"})
      {pid, 0} = tmux(socket, ["display-message", "-p", "\#{pid}"])
      pid = String.trim(pid)

      {_, 0} = System.cmd("kill", ["-STOP", pid])
      on_exit(fn -> System.cmd("kill", ["-CONT", pid]) end)

      started = System.monotonic_time(:millisecond)
      assert Tmux.scrub(500) == {:error, :timeout}
      assert System.monotonic_time(:millisecond) - started < 15_000

      {_, 0} = System.cmd("kill", ["-CONT", pid])
      assert Tmux.scrub() == {:ok, ["JOSEPH_SOME_SETTING"]}
    end
  end

  describe "the names" do
    # A setting the server reads is kept from agents only if its name is
    # one `own?/1` knows. These read the code for the names, so that a
    # new one with a name of another kind fails here and gets decided:
    # the server's own, or shared with what it starts.

    # Read by the server and meant for what it starts as well: where a
    # harness keeps its login, the standard folders and `gh`'s host.
    @shared ~w(
      CLAUDE_CONFIG_DIR CODEX_HOME COPILOT_HOME COPILOT_CUSTOM_INSTRUCTIONS_DIRS
      HOME XDG_RUNTIME_DIR XDG_DATA_HOME XDG_CONFIG_HOME
      MIX_ESBUILD_PATH MIX_TAILWIND_PATH GH_HOST
    )

    # A program started any other way gets the server's whole environment.
    test "every program the code starts is started without them" do
      starts =
        for path <- Path.wildcard("lib/**/*.ex"),
            {:ok, ast} = path |> File.read!() |> Code.string_to_quoted(),
            {_, found} =
              Macro.prewalk(ast, [], fn
                {{:., _, [{:__aliases__, _, [module]}, name]}, meta, args} = node, found
                when {module, name} in [{:System, :cmd}, {:System, :shell}, {:Port, :open}] and
                       is_list(args) ->
                  {node, [{meta[:line], Macro.to_string(args)} | found]}

                node, found ->
                  {node, found}
              end),
            {line, args} <- found,
            do: {"#{path}:#{line}", args}

      # `Joseph.Command` puts it in the options it passes on.
      {command, others} =
        Enum.split_with(starts, fn {at, _} -> at =~ "lib/joseph/command.ex:" end)

      assert command != [] and length(others) > 5

      # Codex's server gets `state.env`, which its `init/1` makes the same way.
      for {at, args} <- others,
          not (at =~ "codex/app_server.ex:" and args =~ "env: state.env"),
          do: assert(args =~ "ServerEnv.", at)
    end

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

      # The locale and Claude Code's auto-compact window are for agents
      # too, and the count is of git's settings in the editor's unit.
      assert [] ==
               Enum.reject(
                 names -- ["LANG", "CLAUDE_CODE_AUTO_COMPACT_WINDOW", "GIT_CONFIG_COUNT"],
                 &ServerEnv.own?/1
               )

      # What the start script exports besides: the two secrets, and the
      # path, which agents are meant to share.
      assert module =~ "export SECRET_KEY_BASE RELEASE_COOKIE"
      assert [] == Enum.reject(exported(module) -- ["PATH"], &ServerEnv.own?/1)
    end

    # The editor's unit is given the operator's variables less these.
    test "the NixOS module's list of the server's own names matches this module's" do
      module = File.read!("nix/module.nix")

      list = fn name ->
        [_, body] = Regex.run(~r/^  #{name} = \[\n(.*?)\n  \];/ms, module)
        for [_, item] <- Regex.scan(~r/"([^"]+)"/, body), do: item
      end

      assert list.("serverOwnPrefixes") == ServerEnv.prefixes()
      assert list.("serverOwnNames") == ServerEnv.names()
    end

    test "every variable the release's scripts export is the server's own" do
      # The `joseph` command, nix/cli.sh, and nix/package.nix, which
      # exports the two MIX_ paths for the build, not for the release.
      cli = "nix/cli.sh" |> File.read!() |> exported()
      assert "JOSEPH_CLI_COMMAND" in cli
      assert [] == Enum.reject(cli, &ServerEnv.own?/1)
      package = "nix/package.nix" |> File.read!() |> exported()
      assert [] == Enum.reject(package, &(ServerEnv.own?(&1) or &1 in @shared))

      # The start script `mix release` writes, from Elixir's own
      # template, so a new Elixir that exports another name fails here.
      release = exported(Mix.Tasks.Release.Init.cli_text())
      assert "RELEASE_COOKIE" in release
      assert [] == Enum.reject(release, &ServerEnv.own?/1)
    end
  end

  # What a shell script exports: `export A=1 B`, one name or several.
  # What it reads without exporting does not reach a child.
  defp exported(script) do
    for [_, list] <- Regex.scan(~r/^\s*export\s+([^\n;|&]+)/m, script),
        word <- String.split(list),
        [_, name | _] <- [Regex.run(~r/\A([A-Za-z_][A-Za-z0-9_]*)(=|\z)/, word)],
        uniq: true,
        do: name
  end
end
