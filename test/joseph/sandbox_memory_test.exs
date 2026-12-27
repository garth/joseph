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
      File.write!(Path.join(login, ".credentials.json"), ~s({"invented":"sign-in"}))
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
      tail /dev/zero
      echo "status=$?" > "$JOSEPH_FILES_DIR/probe.part"
      echo "names:$(env | cut -d= -f1 | sort | tr '\\n' ' ')" >> "$JOSEPH_FILES_DIR/probe.part"
      [ -e /proc/self/fd/9 ] && echo "the options file is still open" >> "$JOSEPH_FILES_DIR/probe.part"
      mv "$JOSEPH_FILES_DIR/probe.part" "$JOSEPH_FILES_DIR/probe"
      exec cat
      """)

      assert {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
      assert launch.instructions =~ "memory limit of 64M"
      assert {:ok, _id} = ClaudeCode.start(session, "the brief", launch)

      lines = probe(session)
      assert line(lines, "status=") == "137"
      assert ClaudeCode.status(session) == :running
      # What finds the user's systemd manager stays outside.
      refute "XDG_RUNTIME_DIR" in String.split(line(lines, "names:"))
      refute "the options file is still open" in lines
      refute File.exists?(Path.join(launch.runtime_dir, "sandbox.args"))
      # The agent has not ended, so there is nothing to report yet.
      assert Sandbox.memory_report(session) == nil
    end

    test "an agent the limit stops leaves word of it for the user", context do
      %{session: session} = context

      stand_in(context.command, """
      #!/bin/sh
      echo started > "$JOSEPH_FILES_DIR/probe"
      sleep 1
      exec tail /dev/zero
      """)

      assert {:ok, launch} = Harness.launch_context(session, ClaudeCode, [])
      assert {:ok, _id} = ClaudeCode.start(session, "the brief", launch)
      assert probe(session) == ["started"]

      report = wait_for(fn -> Sandbox.memory_report(session) end)
      assert report =~ "the sandbox's memory limit had stopped 1 of this task's processes"
      assert report =~ "(64M)"
      assert wait_for(fn -> ClaudeCode.status(session) == :exited end)

      # The task could read the folder the word is left in, and not write to it.
      assert File.read!(Sandbox.memory_marker(launch.runtime_dir)) == "1\n"
    end
  end

  describe "the limit" do
    setup do
      set_up(memory_max: "50%", scope: "/somewhere/systemd-run")
      :ok
    end

    test "is a scope that stops one process and lets the rest carry on" do
      assert Sandbox.scope() ==
               ~w(/somewhere/systemd-run --user --scope --quiet --collect -p MemoryMax=50%
                  -p MemorySwapMax=0 -p OOMPolicy=continue --)

      set_up([])
      assert Sandbox.scope() == []
      assert Sandbox.memory_max() == nil
    end

    test "has the launcher start the sandbox in the scope, under a shell that never holds its options" do
      dir = Path.join(System.tmp_dir!(), "joseph-test/sbm-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Sandbox.memory_marker(dir), "3\n")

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
      assert script =~ ~S|'/somewhere/bwrap' --clearenv "$@" --args 9 -- 'claude' 'it'\''s'|
      # The launcher's own shell does not open the options: the child does.
      [before, _after] = String.split(script, "exec '/somewhere/systemd-run'", parts: 2)
      refute before =~ "exec 9<"
      # Word left by an earlier launch is gone.
      refute File.exists?(Sandbox.memory_marker(dir))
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
    end

    test "is said to the user when the agent has gone and the launcher left word of it" do
      stop_sessions_on_exit()
      parent = running_session(%{kind: "coordinator", name: "coordinator"})
      session = create_session(%{harness: "claude-code", parent_id: parent.id})
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      dir = Joseph.Paths.session_dir(:runtime, session.id)
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      # Word that is not a number, or is a link, counts for nothing.
      File.write!(Sandbox.memory_marker(dir), "many\n")
      assert Sandbox.memory_report(session) == nil
      File.rm!(Sandbox.memory_marker(dir))
      File.ln_s!("/etc/hostname", Sandbox.memory_marker(dir))
      assert Sandbox.memory_report(session) == nil
      File.rm!(Sandbox.memory_marker(dir))
      File.write!(Sandbox.memory_marker(dir), "2\n")

      Fake.exited(true)
      pid = GenServer.whereis(Server.via(session.id))
      Kernel.send(pid, :check_agent)
      Sessions.pending_permissions(session.id)

      assert Repo.get!(Session, session.id).status == "failed"
      assert [%Input{body: body}] = Sessions.list_inputs(parent.id)
      assert body =~ "task_failed"
      assert body =~ "the sandbox's memory limit had stopped 2 of this task's processes"
      refute body =~ "harness_error"
    end
  end
end
