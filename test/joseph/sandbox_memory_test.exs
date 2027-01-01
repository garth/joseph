defmodule Joseph.SandboxMemoryTest do
  # The memory limit of a sandbox, from the inside: a stand-in for the
  # claude command runs a program that grows past the limit, in a real
  # tmux and a real systemd scope.
  use Joseph.DataCase

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside
  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.Harness.{ClaudeCode, Fake}
  alias Joseph.{Sandbox, Sessions}
  alias Joseph.Sessions.{Input, Server, Session}

  @unusable (cond do
               !usable?() -> "bubblewrap cannot make a sandbox here"
               !scope?() -> "systemd makes no scope for this user here"
               true -> false
             end)

  describe "inside" do
    @describetag :tmux
    @describetag skip: @unusable

    setup do
      task = task(%{}, memory_max: "64M")
      login = Path.join(task.dir, "login")
      File.mkdir_p!(login)
      File.chmod!(login, 0o700)
      sign_in = Jason.encode!(%{claudeAiOauth: %{accessToken: "an-invented-token"}})
      File.write!(Path.join(login, ".credentials.json"), sign_in)
      Application.put_env(:joseph, :claude_login_dir, login)

      command = Path.join(task.bin, "claude")

      Application.put_env(:joseph, ClaudeCode,
        command: command,
        config_file: Path.join(task.dir, "claude.json")
      )

      on_exit(fn ->
        for key <- [ClaudeCode, :claude_login_dir], do: Application.delete_env(:joseph, key)
      end)

      Map.put(task, :command, command)
    end

    test "a program that outgrows the limit is stopped, and the agent carries on", context do
      %{session: session} = context

      stand_in(context.command, """
      #!/bin/sh
      # From a pipe: not every tail keeps what it reads from a device.
      head -c 200000000 /dev/zero | tail > /dev/null
      echo "status=$?" > "$JOSEPH_FILES_DIR/probe.part"
      echo "arguments:$(printf '%s' "$*" | tr '\\n' ' ')" >> "$JOSEPH_FILES_DIR/probe.part"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')" >> "$JOSEPH_FILES_DIR/probe.part"
      [ -e /proc/self/fd/9 ] && echo "the options file is still open" >> "$JOSEPH_FILES_DIR/probe.part"
      mv "$JOSEPH_FILES_DIR/probe.part" "$JOSEPH_FILES_DIR/probe"
      exec cat
      """)

      brief = "the brief $$ ${HOME} #{System.unique_integer([:positive])}"
      assert {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
      assert launch.instructions =~ "memory limit of 64M"
      assert {:ok, _id} = ClaudeCode.start(session, brief, launch)

      lines = probe(session)
      assert line(lines, "status=") == "137"
      assert ClaudeCode.status(session) == :running
      # systemd-run replaces nothing in the brief.
      assert line(lines, "arguments:") =~ brief

      # The shell that waits for the sandbox in the scope, systemd-run and
      # bubblewrap are there for as long as the agent, and none of them has
      # the brief on its command line. The agent had, and has become a cat.
      lines_now = for file <- Path.wildcard("/proc/[0-9]*/cmdline"), do: File.read(file)
      marked = for {:ok, text} <- lines_now, text =~ brief, do: String.split(text, <<0>>)
      assert marked == []

      # systemd writes a scope's description in the user's journal. It is
      # a plain one, and not the command line, which holds the brief.
      assert [_ | _] = scopes = scopes()

      for scope <- scopes do
        assert scope["Description"] == "Joseph sandboxed task"
        refute scope.line =~ brief
        refute scope.line =~ context.command
        # Every sandbox is in the one slice, and may hold many processes.
        assert scope["Slice"] == "joseph-tasks.slice"
        assert scope["TasksMax"] == "8192"
      end

      # What finds the user's systemd manager stays outside.
      refute "XDG_RUNTIME_DIR" in String.split(line(lines, "names:"))
      refute "the options file is still open" in lines
      refute File.exists?(Path.join(launch.runtime_dir, "sandbox.args"))
      # The agent has not ended, so there is nothing to report yet.
      assert Sandbox.memory_report(session) == nil
    end

    test "a program the server runs in the task's home is under the limit too", context do
      %{session: session} = context

      # It reads 200 MB into memory, which a sandbox of 64 MB may not hold.
      # The task's folders are there once it has been started.
      assert {:ok, _launch} = Harness.launch_context(session, ClaudeCode, [])
      script = "head -c 200000000 /dev/zero 2>/dev/null | tail > /dev/null; echo status=$?"

      assert {"status=137\n", 0} =
               Sandbox.run_in_home(session, "/bin/sh", ["-c", script], timeout: 20_000)

      # With no limit set it runs as it is.
      set_up(Keyword.delete(context.settings, :memory_max))

      assert {"fine\n", 0} =
               Sandbox.run_in_home(session, "/bin/sh", ["-c", "echo fine"], timeout: 20_000)
    end

    test "an agent the limit stops leaves word of it for the user", context do
      %{session: session} = context

      stand_in(context.command, """
      #!/bin/sh
      echo started > "$JOSEPH_FILES_DIR/probe"
      sleep 1
      # The shell itself, which is the agent here, takes 200 MB.
      kept=$(head -c 200000000 /dev/zero | tr '\\0' a)
      echo "survived" > "$JOSEPH_FILES_DIR/probe"
      """)

      assert {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
      assert {:ok, _id} = ClaudeCode.start(session, "the brief", launch)
      assert probe(session) == ["started"]

      report = wait_for(fn -> Sandbox.memory_report(session) end)
      # The agent, and at times a program of its pipeline after it.
      assert report =~
               ~r/the sandbox's memory limit had stopped [1-9]\d* of this task's processes/

      # It was the task's own limit, and not the one on all the tasks.
      assert report =~ "than a sandbox may hold (64M)"
      assert report =~ "services.joseph.sandbox.memoryMax"
      assert wait_for(fn -> ClaudeCode.status(session) == :exited end)

      # The task could read the folder the word is left in, and not write to it.
      assert File.read!(Sandbox.memory_marker(launch.runtime_dir)) =~ ~r/\A[1-9]\d* [1-9]\d*\n\z/
    end
  end

  describe "the limit" do
    setup do
      set_up(memory_max: "50%", scope: "/somewhere/systemd-run")
      write_policy("sandbox:\n  default: off\n")
      :ok
    end

    test "is a scope that stops one process and lets the rest carry on" do
      assert Sandbox.scope() ==
               ~w(/somewhere/systemd-run --user --scope --quiet --collect
                  --expand-environment=no --slice=joseph-tasks.slice) ++
                 ["--description=Joseph sandboxed task"] ++
                 ~w(-p MemoryMax=50% -p MemorySwapMax=0 -p TasksMax=8192 -p OOMPolicy=continue --)

      set_up([])
      assert Sandbox.scope() == []
      assert Sandbox.memory_max() == nil
    end

    test "has the launcher start the sandbox in the scope, under a shell that never holds its options" do
      dir = Path.join(System.tmp_dir!(), "joseph-test/sbm-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Sandbox.memory_marker(dir), "3 1\n")

      sandbox = %Sandbox{
        command: "/somewhere/bwrap",
        home: "/somewhere/home",
        args: ["--ro-bind", "/nix/store", "/nix/store"],
        pass: ["PATH"],
        scope: Sandbox.scope()
      }

      env = %{"JOSEPH_MCP_TOKEN" => "an-invented-token"}

      [_sh, path] =
        Joseph.Harness.Tmux.launcher(dir, ["claude", "it's"], env, %{sandbox: sandbox})

      script = File.read!(path)

      refute script =~ "an-invented-token"
      assert script =~ Sandbox.scope_setup()
      assert script =~ "exec '/somewhere/systemd-run' '--user' '--scope'"
      assert script =~ "'MemoryMax=50%'"
      assert script =~ "'--slice=joseph-tasks.slice' '--description=Joseph sandboxed task'"
      assert script =~ ~S|'/somewhere/bwrap' --clearenv "$@" --json-status-fd 7 --args 9 -- |
      # The agent's command is in a file of its own, and on no command line
      # of the scope's: the line ends with the program that reads folders
      # (none here), the boot and the time the launch has.
      assert script =~ ~r/' sh '' '[0-9a-f-]+' [0-9]+\n\z/
      refute script =~ "'claude'"
      agent = File.read!(Path.join(dir, "sandbox.agent"))
      assert String.starts_with?(agent, ~S|set -- 'claude' 'it'\''s'| <> "\n")
      # The launcher's own shell does not open the options: the child does.
      [before, _after] = String.split(script, "exec '/somewhere/systemd-run'", parts: 2)
      refute before =~ "exec 9<"
      refute before =~ "sandbox.agent"
      # Word left by an earlier launch is gone.
      refute File.exists?(Sandbox.memory_marker(dir))

      # So it is when the limit has been taken away since, and for an agent
      # that has no sandbox.
      for note <- [%{sandbox: %{sandbox | scope: []}}, %{}] do
        File.write!(Sandbox.memory_marker(dir), "3 1\n")
        Joseph.Harness.Tmux.launcher(dir, ["claude"], env, note)
        refute File.exists?(Sandbox.memory_marker(dir))
      end
    end

    test "that cannot be set starts nothing" do
      {:ok, workspace} = Joseph.Workspaces.create(%{type: "scratch"})
      on_exit(fn -> File.rm_rf!(workspace.path) end)

      session =
        create_session(%{workspace_id: workspace.id})
        |> Ecto.Changeset.change(sandbox: true)
        |> Repo.update!()

      if usable?() do
        assert Sandbox.check(session, ClaudeCode) == {:error, :no_memory_limit}

        assert Harness.launch_context(session, ClaudeCode, []) ==
                 {:error, {:sandbox, :no_memory_limit}}
      end

      assert Sandbox.explain(:no_memory_limit) =~ "JOSEPH_SANDBOX_MEMORY_MAX"
      assert Sandbox.explain(:no_memory_limit) =~ "Nothing was started."

      # A systemd before 254 refuses an option the server gives it, and the
      # user is told that and not that their systemd manager is missing.
      dir = Path.join(System.tmp_dir!(), "joseph-test/sbo-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      old = Path.join(dir, "systemd-run")

      stand_in(old, """
      #!/bin/sh
      echo "systemd-run: unrecognized option '--expand-environment=no'" >&2
      exit 1
      """)

      set_up(memory_max: "50%", scope: old)
      if usable?(), do: assert(Sandbox.check(session, ClaudeCode) == {:error, :old_systemd})
      assert Sandbox.explain(:old_systemd) =~ "systemd 254 or later"
      assert Sandbox.explain(:old_systemd) =~ "Nothing was started."
    end

    test "is said to the user when the agent has gone and the launcher left word of it" do
      {parent, session} = running_task(sandbox: true)

      dir = Joseph.Paths.session_dir(:runtime, session.id)
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      # Word that is not two numbers, or is a link, counts for nothing.
      for word <- ["many\n", "2\n", "0 0\n"] do
        File.write!(Sandbox.memory_marker(dir), word)
        assert Sandbox.memory_report(session) == nil
      end

      File.rm!(Sandbox.memory_marker(dir))
      File.ln_s!("/etc/hostname", Sandbox.memory_marker(dir))
      assert Sandbox.memory_report(session) == nil
      File.rm!(Sandbox.memory_marker(dir))
      # Only the limit on all the sandboxed tasks together was reached.
      File.write!(Sandbox.memory_marker(dir), "1 0\n")
      assert Sandbox.memory_report(session) =~ "the sandboxed tasks together needed more memory"
      assert Sandbox.memory_report(session) =~ "services.joseph.sandbox.memoryTotal"
      refute Sandbox.memory_report(session) =~ "memoryMax"
      File.write!(Sandbox.memory_marker(dir), "2 2\n")
      assert Sandbox.memory_report(session) =~ "services.joseph.sandbox.memoryMax"

      body = exit_report(parent, session)
      assert body =~ "the sandbox's memory limit had stopped 2 of this task's processes"
      refute body =~ "harness_error"
    end

    test "is not looked for when the agent of a task outside the sandbox has gone" do
      {parent, session} = running_task(sandbox: false)

      dir = Joseph.Paths.session_dir(:runtime, session.id)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Sandbox.memory_marker(dir), "2 2\n")
      assert Sandbox.memory_report(session) == nil

      unusable_runtime()
      assert exit_report(parent, session) =~ "agent_exited"
    end

    test "leaves the ordinary reason when the launcher's word cannot be read" do
      {parent, session} = running_task(sandbox: true)

      unusable_runtime()
      assert Sandbox.memory_report(session) == nil
      assert exit_report(parent, session) =~ "agent_exited"
    end

    # A task in a turn, with the session upstream that is told how it ends.
    # The fake harness has no sandbox to start in, so a sandboxed task is
    # marked as one once it runs.
    defp running_task(sandbox: sandbox) do
      stop_sessions_on_exit()
      parent = running_session(%{kind: "coordinator", name: "coordinator"})
      session = create_session(%{harness: "claude-code", parent_id: parent.id})
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"} = session} = Sessions.start(session.id)

      session = session |> Ecto.Changeset.change(sandbox: sandbox) |> Repo.update!()
      :sys.replace_state(Server.via(session.id), &%{&1 | session: session})
      {parent, session}
    end

    # The agent goes. The session's process records it and lives on, and
    # what the session upstream is told is the answer.
    defp exit_report(parent, session) do
      pid = GenServer.whereis(Server.via(session.id))
      Fake.exited(true)
      Kernel.send(pid, :check_agent)
      Sessions.pending_permissions(session.id)

      assert GenServer.whereis(Server.via(session.id)) == pid
      assert Repo.get!(Session, session.id).status == "failed"
      assert [%Input{body: body}] = Sessions.list_inputs(parent.id)
      assert body =~ "task_failed"
      body
    end

    # A runtime location that is a file, so that no folder in it can be
    # made, closed or read.
    defp unusable_runtime do
      paths = Application.fetch_env!(:joseph, :paths)
      file = Path.join(System.tmp_dir!(), "joseph-test/rt-#{System.unique_integer([:positive])}")
      File.write!(file, "")
      Application.put_env(:joseph, :paths, Keyword.put(paths, :runtime, file))

      on_exit(fn ->
        Application.put_env(:joseph, :paths, paths)
        File.rm!(file)
      end)
    end
  end
end
