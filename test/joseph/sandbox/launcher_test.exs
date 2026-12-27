defmodule Joseph.Sandbox.LauncherTest do
  # How an agent is started in the sandbox: its token and settings go to
  # bubblewrap in a private file that is gone before the agent runs, and
  # nothing of them is in the launcher or on a command line.
  use ExUnit.Case, async: true

  import Joseph.SandboxHelpers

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
    assert script =~ ~s(exec '/somewhere/bwrap' --clearenv "$@" --args 9 -- 'claude' '--flag')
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
  end

  test "a start that is given up leaves neither file behind", %{dir: dir} do
    Tmux.launcher(dir, ["claude"], %{"JOSEPH_MCP_TOKEN" => @token}, %{sandbox: sandbox()})
    Tmux.remove_launcher(dir)
    refute File.exists?(Path.join(dir, "sandbox.args"))
    refute File.exists?(Path.join(dir, "launch.sh"))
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

  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "run for real, the agent gets its settings and both files are gone", %{dir: dir} do
    out = Path.join(dir, "out")
    File.mkdir_p!(out)

    sandbox = %Sandbox{
      command: bwrap(),
      home: dir,
      args:
        Sandbox.Mounts.namespaces() ++
          ~w(--proc /proc --dev /dev --ro-bind /nix/store /nix/store) ++
          ["--ro-bind-try", "/bin", "/bin", "--ro-bind-try", "/usr", "/usr"] ++
          ["--ro-bind-try", "/lib", "/lib", "--ro-bind-try", "/lib64", "/lib64"] ++
          ["--bind", out, out],
      pass: ["PATH"],
      env: %{"HOME" => "/home/someone"}
    }

    script = ~s(env > "#{out}/env"; ls /proc/self/fd > "#{out}/fds")
    env = %{"JOSEPH_MCP_TOKEN" => @token, "QUOTED" => "it's here"}
    [sh, path] = Tmux.launcher(dir, ["sh", "-c", script], env, %{sandbox: sandbox})

    given = ["PATH=#{System.get_env("PATH")}", "LEFT_OUT=x", "JOSEPH_SECRET_KEY_BASE=y"]
    assert {_, 0} = System.cmd("env", ["-i"] ++ given ++ [sh, path], stderr_to_stdout: true)

    seen = out |> Path.join("env") |> File.read!() |> String.split("\n", trim: true)
    assert "JOSEPH_MCP_TOKEN=#{@token}" in seen
    assert "QUOTED=it's here" in seen
    assert "HOME=/home/someone" in seen
    assert "PATH=#{System.get_env("PATH")}" in seen
    refute Enum.any?(seen, &String.starts_with?(&1, "LEFT_OUT="))
    refute Enum.any?(seen, &String.starts_with?(&1, "JOSEPH_SECRET"))
    # The file of options is not left open for the agent.
    refute "9" in (out |> Path.join("fds") |> File.read!() |> String.split())

    refute File.exists?(path)
    refute File.exists?(Path.join(dir, "sandbox.args"))
  end
end
