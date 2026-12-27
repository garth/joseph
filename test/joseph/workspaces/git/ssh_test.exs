defmodule Joseph.Workspaces.Git.SshTest do
  # Fetches over SSH from an sshd of its own, on a port of this machine,
  # with keys and a known_hosts file made for the test. SSH reads a
  # configuration that includes a file of root's, as NixOS's does.
  #
  # Changes application config and the environment, so it runs alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Joseph.Workspaces.Git
  alias Joseph.Workspaces.Git.Ssh

  # On NixOS both are in the Nix store, and the first is the file its own
  # ssh_config includes.
  @roots_files [
    "/run/current-system/systemd/lib/systemd/ssh_config.d/20-systemd-ssh-proxy.conf",
    "/usr/lib/systemd/ssh_config.d/20-systemd-ssh-proxy.conf",
    "/etc/ssh/ssh_config"
  ]
  @roots_file Enum.find(@roots_files, &File.regular?/1)

  @sshd System.find_executable("sshd") ||
          Enum.find(["/usr/sbin/sshd", "/usr/bin/sshd"], &File.exists?/1)

  if @sshd == nil or @roots_file == nil do
    @moduletag skip: "needs sshd and an SSH configuration file of root's"
  end

  @moduletag :bwrap

  @setup "the server's own SSH setup did not allow it, such as its configuration files or its " <>
           "known hosts"
  @sign_in "the remote did not accept the server's sign-in"
  @unreachable "the remote could not be reached, or did not answer in time"

  setup do
    tmp = Path.join(System.tmp_dir!(), "joseph-test/ssh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    apps = for key <- [:git_jail, :git_hosts, :git_connect_timeout], do: {key, app(key)}
    ssh = System.get_env("GIT_SSH_COMMAND")

    on_exit(fn ->
      for {key, value} <- apps, do: put_app(key, value)

      if ssh,
        do: System.put_env("GIT_SSH_COMMAND", ssh),
        else: System.delete_env("GIT_SSH_COMMAND")

      File.rm_rf!(tmp)
    end)

    put_app(:git_jail, System.find_executable("bwrap"))
    put_app(:git_hosts, ["remote-alias"])

    for name <- ~w(host other-host user other-user),
        do: cmd!("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", Path.join(tmp, name)])

    remote = Path.join(tmp, "remote.git")
    main = Path.join(tmp, "main")
    cmd!("git", ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    commit!(tmp, "first")
    cmd!("git", ["clone", "--quiet", remote, main])
    cmd!("git", ["-C", main, "remote", "set-url", "origin", "remote-alias:#{remote}"])
    commit!(tmp, "second")

    port = start_sshd(tmp)
    context = %{tmp: tmp, main: main, port: port}
    known_host(context, "host")
    configure(context)
    context
  end

  test "a fetch works with a configuration that includes a file of root's", context do
    assert %File.Stat{uid: 0} = File.stat!(@roots_file)
    before = File.read!(@roots_file)

    assert Git.fetch_or_refused(context.main, "origin") == :ok
    assert latest(context) == "second"
    assert File.read!(@roots_file) == before
  end

  test "a fetch works without the sandbox", context do
    put_app(:git_jail, nil)
    assert Git.fetch_or_refused(context.main, "origin") == :ok
    assert latest(context) == "second"
  end

  test "the remote's default branch is found the same way", context do
    cmd!("git", ["-C", context.main, "symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])
    assert Git.default_branch(context.main, "origin", ask: false) == nil
    assert Git.default_branch(context.main, "origin") == "main"
  end

  test "a host with another key, or an unknown one, is refused", context do
    known_host(context, "other-host")
    assert failure(context) == @setup
    File.write!(Path.join(context.tmp, "known_hosts"), "")
    assert failure(context) == @setup
    assert latest(context) == "first"
  end

  test "a configuration file others can write to is refused", context do
    loose = Path.join(context.tmp, "loose.conf")
    File.write!(loose, "# nothing\n")
    File.chmod!(loose, 0o666)
    configure(context, before: "Include #{loose}\n")

    assert failure(context) == @setup
    assert latest(context) == "first"
  end

  test "a key the remote does not take is a sign-in it did not accept", context do
    configure(context, key: "other-user")
    assert failure(context) == @sign_in
  end

  test "a host that takes no connection is given up on early", context do
    put_app(:git_connect_timeout, 1_000)
    port = silent_port()
    configure(context, port: port)
    assert {took, @unreachable} = timed(fn -> failure(context) end)
    assert took < 10_000

    put_app(:git_hosts, ["127.0.0.1"])

    for scheme <- ~w(http https git) do
      url = "#{scheme}://127.0.0.1:#{port}/a.git"
      cmd!("git", ["-C", context.main, "remote", "set-url", "origin", url])
      assert {took, @unreachable} = timed(fn -> failure(context) end)
      assert took < 10_000
    end
  end

  test "a proxy slower than the connection's limit is waited for", context do
    put_app(:git_connect_timeout, 1_000)
    script = Path.join(context.tmp, "proxy")
    # One process, so that nothing is left holding the connection when SSH
    # ends the proxy.
    serve = "exec #{@sshd} -i -E /dev/null -f #{Path.join(context.tmp, "sshd_config")}"
    File.write!(script, "#!/bin/sh\nsleep 3\n#{serve}\n")
    File.chmod!(script, 0o755)
    configure(context, before: "ProxyCommand #{script}\n")

    assert Git.fetch_or_refused(context.main, "origin") == :ok
    assert latest(context) == "second"
  end

  test "a proxy that never connects ends with the fetch's own limit", context do
    timeout = app(:git_timeout)
    on_exit(fn -> put_app(:git_timeout, timeout) end)
    put_app(:git_timeout, 2_000)
    configure(context, before: "ProxyCommand sleep 60\n")

    assert {took, @unreachable} = timed(fn -> failure(context) end)
    assert took < 20_000
  end

  test "a port nothing listens on cannot be reached", context do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    configure(context, port: port)
    assert failure(context) == @unreachable
  end

  describe "look/3" do
    test "gives root's files, by their real paths, and no others", context do
      found = Ssh.look(ssh(context), "remote-alias:a/b.git", [])
      assert Joseph.Workspaces.Git.Dirs.real(@roots_file) in found.files
      refute config(context) in found.files
      assert Enum.all?(found.files, &(File.lstat!(&1).uid == 0))
      assert found.connect_timeout?
    end

    test "leaves a time limit of the configuration's own", context do
      configure(context, before: "ConnectTimeout 7\n")
      refute Ssh.look(ssh(context), "ssh://me@remote-alias:22/a/b.git", []).connect_timeout?
    end

    test "gives no time limit to a proxy command or a jump host", context do
      for proxy <- ["ProxyCommand nc %h %p", "ProxyJump jump.example"] do
        configure(context, before: proxy <> "\n")
        refute Ssh.look(ssh(context), "remote-alias:a/b.git", []).connect_timeout?
      end

      configure(context, before: "ProxyCommand none\n")
      assert Ssh.look(ssh(context), "remote-alias:a/b.git", []).connect_timeout?
    end

    test "says in the log that a path was too long for SSH to report", context do
      dir = Path.join([context.tmp, String.duplicate("a", 120), String.duplicate("b", 120)])
      File.mkdir_p!(dir)
      link = Path.join(dir, "root.conf")
      File.ln_s!(@roots_file, link)
      look = fn -> Ssh.look(ssh(context), "remote-alias:a/b.git", []) end

      assert {%{files: [_ | _]}, log} = with_log(look)
      refute log =~ "longer than"

      configure(context, before: "Include #{link}\n")
      assert {_found, log} = with_log(look)
      assert log =~ "a configuration file whose path is longer than the 200 bytes"
    end

    test "asks about the user, host and port git connects to", context do
      seen = Path.join(context.tmp, "seen")
      script = Path.join(context.tmp, "asked")
      File.write!(script, "#!/bin/sh\necho \"$*\" >> '#{seen}'\n")
      File.chmod!(script, 0o755)

      for url <- ["ssh://me@h.example:2222/a", "ssh://h.example/a", "me@h.example:a", "h:a"],
          do: assert(%{files: [], connect_timeout?: false} = Ssh.look(script, url, []))

      assert File.read!(seen) |> String.split("\n", trim: true) == [
               "-G -v -p 2222 me@h.example",
               "-G -v h.example",
               "-G -v me@h.example",
               "-G -v h"
             ]
    end
  end

  test "sound?/1 takes only a regular file of root's", context do
    assert Ssh.sound?(Joseph.Workspaces.Git.Dirs.real(@roots_file))
    refute Ssh.sound?(config(context))
    refute Ssh.sound?("/")
    refute Ssh.sound?("/dev/null")
    refute Ssh.sound?("/nowhere")
  end

  ## Helpers

  # The reason of a fetch that failed, which the log has too, with nothing
  # of what SSH or git said.
  defp failure(context) do
    {result, log} = with_log(fn -> Git.fetch_or_refused(context.main, "origin") end)
    assert {:failed, reason} = result
    assert log =~ "could not fetch in #{context.main}, because #{reason}"
    refute log =~ ~r/fatal|remote-alias|ssh:/
    reason
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp latest(context),
    do: cmd!("git", ["-C", context.main, "log", "-1", "--format=%s", "refs/remotes/origin/main"])

  defp config(context), do: Path.join(context.tmp, "ssh_config")
  defp ssh(context), do: "ssh -F #{config(context)}"

  defp known_host(context, key) do
    [type, public | _] = context.tmp |> Path.join(key <> ".pub") |> File.read!() |> String.split()
    line = "[127.0.0.1]:#{context.port} #{type} #{public}\n"
    File.write!(Path.join(context.tmp, "known_hosts"), line)
  end

  defp configure(context, opts \\ []) do
    File.write!(config(context), """
    #{opts[:before]}
    Host remote-alias
      HostName 127.0.0.1
      Port #{opts[:port] || context.port}
      IdentityFile #{Path.join(context.tmp, opts[:key] || "user")}
      IdentitiesOnly yes
      IdentityAgent none
      UserKnownHostsFile #{Path.join(context.tmp, "known_hosts")}
      GlobalKnownHostsFile /dev/null

    Host *
      Include #{@roots_file}
    """)

    System.put_env("GIT_SSH_COMMAND", ssh(context))
  end

  defp commit!(tmp, message) do
    work = Path.join(tmp, "work-" <> message)
    cmd!("git", ["clone", "--quiet", Path.join(tmp, "remote.git"), work])

    cmd!(
      "git",
      ["-C", work, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit"] ++
        ["--quiet", "--allow-empty", "-m", message]
    )

    cmd!("git", ["-C", work, "push", "--quiet", "origin", "HEAD:main"])
  end

  # A server for this test alone, which takes one key and serves git.
  defp start_sshd(tmp, tries \\ 5) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    serve = Path.join(tmp, "serve")
    git = Path.dirname(System.find_executable("git"))
    File.write!(serve, "#!/bin/sh\nPATH=#{git}:$PATH\neval \"exec $SSH_ORIGINAL_COMMAND\"\n")
    File.chmod!(serve, 0o755)

    File.write!(Path.join(tmp, "sshd_config"), """
    ListenAddress 127.0.0.1:#{port}
    HostKey #{Path.join(tmp, "host")}
    AuthorizedKeysFile #{Path.join(tmp, "user.pub")}
    ForceCommand #{serve}
    StrictModes no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PidFile none
    """)

    daemon =
      Port.open({:spawn_executable, @sshd}, [
        :binary,
        :stderr_to_stdout,
        :exit_status,
        args: ["-D", "-e", "-f", Path.join(tmp, "sshd_config")]
      ])

    {:os_pid, pid} = Port.info(daemon, :os_pid)
    on_exit(fn -> System.cmd("kill", [to_string(pid)], stderr_to_stdout: true) end)

    receive do
      {^daemon, {:data, "Server listening" <> _}} -> port
      {^daemon, {:exit_status, _}} when tries > 1 -> start_sshd(tmp, tries - 1)
    after
      5_000 -> flunk("sshd did not start: #{inspect(Process.info(self(), :messages))}")
    end
  end

  # A port that lets a connection wait: its queue is full and nobody takes
  # anything from it.
  defp silent_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, backlog: 0)
    {:ok, port} = :inet.port(socket)

    for _ <- 1..4, do: :gen_tcp.connect({127, 0, 0, 1}, port, [], 100)

    assert {:error, :timeout} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 300)
    port
  end

  defp cmd!(program, args) do
    {output, status} = System.cmd(program, args, stderr_to_stdout: true)
    assert status == 0, "#{program} #{Enum.join(args, " ")}: #{output}"
    String.trim(output)
  end

  defp app(key), do: Application.get_env(:joseph, key)
  defp put_app(key, nil), do: Application.delete_env(:joseph, key)
  defp put_app(key, value), do: Application.put_env(:joseph, key, value)
end
