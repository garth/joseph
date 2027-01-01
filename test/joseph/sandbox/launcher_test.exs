defmodule Joseph.Sandbox.LauncherTest do
  # How an agent is started in the sandbox: its token and settings go to
  # bubblewrap in a private file that is gone before the agent runs, and
  # nothing of them is in the launcher or on a command line.
  use ExUnit.Case, async: true

  import Joseph.SandboxHelpers
  import Joseph.SandboxInside, only: [wait_for: 1]

  alias Joseph.Harness.Tmux
  alias Joseph.Sandbox

  @token "an-invented-token"

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-test/sbl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp sandbox(args \\ ["--ro-bind", "/nix/store", "/nix/store"]) do
    %Sandbox{
      command: "/somewhere/bwrap",
      home: "/somewhere/home",
      args: args,
      pass: ["PATH", "TERM", "HOME", "not a name"],
      env: %{"HOME" => "/home/someone", "GIT_CONFIG_COUNT" => "0"}
    }
  end

  test "the launcher holds no value of the task's, and the options file is private", %{dir: dir} do
    env = %{"JOSEPH_MCP_TOKEN" => @token, "QUOTED" => "it's two\nlines"}
    [_sh, path] = Tmux.launcher(dir, ["claude", "--flag"], env, %{sandbox: sandbox()})

    script = File.read!(path)
    refute script =~ @token
    refute script =~ ~r/^export /m
    refute script =~ "it's two"
    # Bubblewrap runs a shell that says the sandbox is there, and that
    # shell runs the agent.
    assert script =~
             ~s(exec '/somewhere/bwrap' --clearenv "$@" --json-status-fd 7 --args 9 -- /bin/sh -c ')

    # After the program that reads folders, which has no path here, comes
    # the time the launch has, by the machine's boot clock, and the boot.
    [_, boot, deadline] = Regex.run(~r/' sh '' '([0-9a-f-]+)' ([0-9]+)\n\z/, script)
    assert boot == String.trim(File.read!("/proc/sys/kernel/random/boot_id"))
    [claim] = Path.wildcard(Path.join(dir, "launch-*.waiting"))
    assert %{"until" => until} = claim |> File.read!() |> Jason.decode!()
    assert Integer.to_string(until) == deadline
    assert script =~ "exec 8> '#{dir}/sandbox.inside' 7> '#{dir}/sandbox.status'"
    # What the agent keeps of the server's environment is named, one by one.
    assert script =~ ~s(if [ "${PATH+x}" ]; then set -- "$@" --setenv PATH "$PATH"; fi)
    assert script =~ ~s(--setenv TERM "$TERM")
    # A name with a value of its own is not taken from the server's, and
    # one that is no name is not written into the script.
    refute script =~ ~s("$HOME")
    refute script =~ "not a name"

    file = Path.join(dir, "sandbox.args")
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    options = file |> File.read!() |> String.split(<<0>>, trim: true)
    assert Enum.take(options, 3) == ["--ro-bind", "/nix/store", "/nix/store"]

    settings = pairs(options, "--setenv")
    assert {"JOSEPH_MCP_TOKEN", @token} in settings
    assert {"QUOTED", "it's two\nlines"} in settings
    assert {"HOME", "/home/someone"} in settings
    assert String.ends_with?(File.read!(file), <<0>>)

    # The agent's command, which has the brief in it, is not in the launcher
    # but in a private file that the shell inside reads.
    refute script =~ "--flag"
    agent = Path.join(dir, "sandbox.agent")
    assert Bitwise.band(File.stat!(agent).mode, 0o777) == 0o600
    assert File.read!(agent) =~ ~r/\Aset -- 'claude' '--flag'\n/

    # Where the sandbox says it is there is private too, and empty.
    inside = Path.join(dir, "sandbox.inside")
    assert %File.Stat{mode: mode, size: 0} = File.stat!(inside)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "each launcher starts with nothing said from inside", %{dir: dir} do
    inside = Path.join(dir, "sandbox.inside")
    Tmux.launcher(dir, ["claude"], %{}, %{sandbox: sandbox()})
    File.write!(inside, "inside\n")
    Tmux.launcher(dir, ["claude"], %{}, %{sandbox: sandbox()})
    assert File.read!(inside) == ""
  end

  test "a start that is given up leaves none of the files behind", %{dir: dir} do
    Tmux.launcher(dir, ["claude"], %{"JOSEPH_MCP_TOKEN" => @token}, %{sandbox: sandbox()})
    Tmux.remove_launcher(dir)

    for name <- ~w(sandbox.args sandbox.agent launch.sh),
        do: refute(File.exists?(Path.join(dir, name)))
  end

  test "a name that is no name, or a zero byte, is refused before anything is written", %{
    dir: dir
  } do
    assert_raise ArgumentError, fn ->
      Tmux.launcher(dir, ["claude"], %{"A B" => "x"}, %{sandbox: sandbox()})
    end

    assert_raise ArgumentError, fn ->
      Tmux.launcher(dir, ["claude"], %{"A" => "x" <> <<0>> <> "--bind"}, %{sandbox: sandbox()})
    end

    assert_raise ArgumentError, fn ->
      Tmux.launcher(dir, ["claude"], %{}, %{sandbox: sandbox(["--bind", "/a" <> <<0>>, "/a"])})
    end

    refute File.exists?(Path.join(dir, "sandbox.args"))
  end

  test "a launcher that could not be written leaves neither the token nor the brief", %{dir: dir} do
    left = fn ->
      Enum.filter(~w(sandbox.args sandbox.agent), &File.exists?(Path.join(dir, &1)))
    end

    env = %{"JOSEPH_MCP_TOKEN" => @token}

    # Refused after the brief was written.
    assert_raise ArgumentError, fn ->
      Tmux.launcher(dir, ["claude", "the brief"], %{"A B" => "x"}, %{sandbox: sandbox()})
    end

    assert left.() == []

    # Something in the way of a file that is written after both of them.
    for name <- ~w(sandbox.inside launch.sh) do
      File.mkdir_p!(Path.join([dir, name, "in-the-way"]))

      assert_raise File.Error, fn ->
        Tmux.launcher(dir, ["claude", "the brief"], env, %{sandbox: sandbox()})
      end

      assert left.() == []
      File.rm_rf!(Path.join(dir, name))
    end
  end

  # A sandbox that bubblewrap can make here, with `out` to write in.
  defp real_sandbox(dir, out, more \\ []) do
    %Sandbox{
      command: bwrap(),
      home: dir,
      args:
        Sandbox.Mounts.namespaces() ++
          ~w(--proc /proc --dev /dev --ro-bind /nix/store /nix/store) ++
          ["--ro-bind-try", "/bin", "/bin", "--ro-bind-try", "/usr", "/usr"] ++
          ["--ro-bind-try", "/lib", "/lib", "--ro-bind-try", "/lib64", "/lib64"] ++
          ["--bind", out, out] ++ more,
      pass: ["PATH"],
      env: %{"HOME" => "/home/someone"}
    }
  end

  defp run(sh, path) do
    given = ["PATH=#{System.get_env("PATH")}", "LEFT_OUT=x", "JOSEPH_SECRET_KEY_BASE=y"]
    System.cmd("env", ["-i"] ++ given ++ [sh, path], stderr_to_stdout: true)
  end

  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, the agent gets its settings and both files are gone", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)

    script = ~s(env > "#{out}/env"; ls /proc/self/fd > "#{out}/fds"; sleep 0.5)
    env = %{"JOSEPH_MCP_TOKEN" => @token, "QUOTED" => "it's here"}

    [sh, path] =
      Tmux.launcher(dir, ["sh", "-c", script], env, %{sandbox: real_sandbox(dir, out)})

    assert {_, 0} = run(sh, path)

    seen = out |> Path.join("env") |> File.read!() |> String.split("\n", trim: true)
    assert "JOSEPH_MCP_TOKEN=#{@token}" in seen
    assert "QUOTED=it's here" in seen
    assert "HOME=/home/someone" in seen
    assert "PATH=#{System.get_env("PATH")}" in seen
    refute Enum.any?(seen, &String.starts_with?(&1, "LEFT_OUT="))
    refute Enum.any?(seen, &String.starts_with?(&1, "JOSEPH_SECRET"))
    # Neither the file of options, nor the one with the agent's command, nor
    # the one the sandbox reports in is left open for the agent.
    open = out |> Path.join("fds") |> File.read!() |> String.split()
    for descriptor <- ~w(6 8 9), do: refute(descriptor in open)

    refute File.exists?(path)
    refute File.exists?(Path.join(dir, "sandbox.args"))
    refute File.exists?(Path.join(dir, "sandbox.agent"))
    # The sandbox said from inside that it was there.
    assert File.read!(Path.join(dir, "sandbox.inside")) == "inside\n"
  end

  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, a sandbox that cannot be made says nothing and runs nothing", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    inside = Path.join(dir, "sandbox.inside")
    agent = ["sh", "-c", ~s(echo ran > "#{out}/ran")]

    # Bubblewrap is told to mount a folder that is not there.
    missing = ["--ro-bind", Path.join(dir, "not-there"), "/mnt"]
    [sh, path] = Tmux.launcher(dir, agent, %{}, %{sandbox: real_sandbox(dir, out, missing)})
    assert {_, status} = run(sh, path)
    assert status != 0
    # The launcher ran, and the sandbox never said it was there.
    refute File.exists?(path)
    assert File.read!(inside) == ""
    refute File.exists?(Path.join(out, "ran"))

    # A command that is not in the sandbox is not run, and nothing is said.
    [sh, path] =
      Tmux.launcher(dir, ["no-such-command-here"], %{}, %{sandbox: real_sandbox(dir, out)})

    assert {output, 127} = run(sh, path)
    assert output =~ "no-such-command-here is not in the sandbox"
    assert File.read!(inside) == ""

    # Nor is one that is there and cannot be run, since the interpreter it
    # names is missing.
    broken = Path.join(out, "broken")
    File.write!(broken, "#!/no/such/interpreter\n")
    File.chmod!(broken, 0o755)
    [sh, path] = Tmux.launcher(dir, [broken], %{}, %{sandbox: real_sandbox(dir, out)})
    assert {_, status} = run(sh, path)
    assert status in [126, 127]
    assert File.read!(inside) == ""
  end

  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, only the agent itself has the brief on its command line", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    brief = "an invented brief, it's #{System.unique_integer([:positive])}\n$HOME `id`"

    # The agent says what it was given, and stays until it is told to end.
    script = ~s(printf %s "$1" > "#{out}/given"; until [ -e "#{out}/end" ]; do sleep 0.05; done)
    agent = ["sh", "-c", script, "agent", brief]
    [sh, path] = Tmux.launcher(dir, agent, %{}, %{sandbox: real_sandbox(dir, out)})
    refute File.read!(path) =~ "an invented brief"

    run = Task.async(fn -> run(sh, path) end)
    assert wait_for(fn -> File.read(Path.join(out, "given")) == {:ok, brief} end)

    # The sandbox's own processes are there to be looked at, and of all that
    # run only the agent has the brief.
    lines = for file <- Path.wildcard("/proc/[0-9]*/cmdline"), do: File.read(file)
    lines = for {:ok, line} <- lines, do: String.split(line, <<0>>)
    assert Enum.any?(lines, &(bwrap() in &1))
    marked = Enum.filter(lines, fn line -> Enum.any?(line, &(&1 =~ brief)) end)
    assert [["sh", "-c", ^script, "agent", ^brief | _]] = marked

    File.write!(Path.join(out, "end"), "")
    assert {_, 0} = Task.await(run)
  end

  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, what has to be done first is done, or there is no agent", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    inside = Path.join(dir, "sandbox.inside")
    agent = ["sh", "-c", ~s(echo "ran $KEPT" > "#{out}/ran"; sleep 0.5)]

    # It has the agent's command as its arguments, and what it sets or takes
    # away the agent has.
    start = fn prepare ->
      note = %{sandbox: real_sandbox(dir, out), prepare: prepare}
      [sh, path] = Tmux.launcher(dir, agent, %{"KEPT" => "an invented key"}, note)
      {_output, status} = run(sh, path)
      {status, File.read!(inside), File.read(Path.join(out, "ran"))}
    end

    assert start.(~s(echo "$1" > "#{out}/first"; unset KEPT)) ==
             {0, "preparing\nprepared\ninside\n", {:ok, "ran \n"}}

    assert File.read!(Path.join(out, "first")) == "sh\n"
    File.rm!(Path.join(out, "ran"))

    assert start.("return 1") == {71, "preparing\n", {:error, :enoent}}
  end

  # The server judges a folder and bubblewrap mounts it a moment later.
  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, a folder swapped since it was checked stops the start", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    given = Path.join(dir, "given")
    File.mkdir_p!(given)
    {identity, 0} = System.cmd("stat", ["-c", "%d:%i", given])
    agent = ["sh", "-c", ~s(echo ran > "#{out}/ran")]

    sandbox = %{
      real_sandbox(dir, out, ["--ro-bind", given, given])
      | stat: System.find_executable("stat"),
        pins: [{given, String.trim(identity)}]
    }

    [sh, path] = Tmux.launcher(dir, agent, %{}, %{sandbox: sandbox})
    assert {_, 0} = run(sh, path)
    assert File.exists?(Path.join(out, "ran"))
    File.rm!(Path.join(out, "ran"))

    # The folder is moved away and another put where it was, first by a
    # link and then by a folder.
    File.rename!(given, given <> ".old")

    for put <- [fn -> File.ln_s!(out, given) end, fn -> File.mkdir!(given) end] do
      File.rm_rf!(given)
      put.()
      [sh, path] = Tmux.launcher(dir, agent, %{}, %{sandbox: sandbox})
      assert {output, 70} = run(sh, path)
      assert output =~ "#{given} is not the folder that was checked"
      refute File.exists?(Path.join(out, "ran"))
      assert File.read!(Path.join(dir, "sandbox.inside")) == ""
    end
  end

  # Some shells read a process's command line a byte at a time and get
  # only the beginning of it when the process ends meanwhile. Here the
  # wait between two looks takes no time, so that this happens often.
  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, a shell that ends while it is looked at has not become the agent",
       %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)
    inside = Path.join(dir, "sandbox.inside")

    for {name, text} <- [
          {"sleep", "#!/bin/sh\n"},
          {"broken", "#!/no/such/interpreter\n"},
          {"agent", "#!/bin/sh\nPATH=${PATH#*:}\nsleep 0.2\n"}
        ] do
      File.write!(Path.join(out, name), text)
      File.chmod!(Path.join(out, name), 0o755)
    end

    start = fn name ->
      sandbox = real_sandbox(dir, out)
      env = %{"PATH" => out <> ":" <> System.get_env("PATH")}
      [sh, path] = Tmux.launcher(dir, [Path.join(out, name)], env, %{sandbox: sandbox})
      {_, status} = run(sh, path)
      {status, File.read!(inside)}
    end

    for _ <- 1..20 do
      assert {status, ""} = start.("broken")
      assert status in [126, 127]
    end

    for _ <- 1..5, do: assert(start.("agent") == {0, "inside\n"})
  end
end
