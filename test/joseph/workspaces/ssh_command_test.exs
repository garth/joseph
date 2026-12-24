defmodule Joseph.Workspaces.SshCommandTest do
  use ExUnit.Case, async: false

  alias Joseph.Workspaces.SshCommand

  setup do
    on_exit(fn -> Application.delete_env(:joseph, :ssh_destination) end)

    dir = Path.join(System.tmp_dir!(), "joseph-ssh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Runs `command` as the user's shell would, with a stand-in for ssh that
  # runs what it is given as the shell on the server would, and a login
  # shell that prints the folder it was started in.
  defp run(command, dir) do
    fake_ssh = Path.join(dir, "ssh")
    File.write!(fake_ssh, ~s(#!/bin/sh\nshift 2\nexec sh -c "$*"\n))
    login = Path.join(dir, "login")
    File.write!(login, "#!/bin/sh\npwd\n")
    File.chmod!(fake_ssh, 0o755)
    File.chmod!(login, 0o755)

    System.cmd("sh", ["-c", command],
      env: [{"PATH", dir <> ":" <> System.get_env("PATH")}, {"SHELL", login}],
      stderr_to_stdout: true
    )
  end

  test "a plain path is written as it is" do
    assert SshCommand.command("/var/lib/joseph/workspaces/web", "garth@joseph.example") ==
             ~s(ssh -t garth@joseph.example 'cd /var/lib/joseph/workspaces/web && exec "$SHELL" -l')
  end

  test "a path with spaces is quoted for both shells", %{dir: dir} do
    path = Path.join(dir, "my project")
    File.mkdir_p!(path)

    command = SshCommand.command(path, "garth@joseph.example")
    assert command =~ ~s(cd '\\''#{path}'\\'' && exec)
    assert run(command, dir) == {path <> "\n", 0}
  end

  test "quotes, dollars, backquotes and semicolons stay part of the name", %{dir: dir} do
    path = Path.join(dir, ~s(it's "$HOME" `id`; rm -rf x))
    File.mkdir_p!(path)

    assert run(SshCommand.command(path, "garth@joseph.example"), dir) == {path <> "\n", 0}
  end

  test "the destination is the configured one, or the web app's host" do
    assert SshCommand.destination() == JosephWeb.Endpoint.host()

    Application.put_env(:joseph, :ssh_destination, "garth@joseph.example")
    assert SshCommand.destination() == "garth@joseph.example"

    assert SshCommand.command("/srv/app") ==
             ~s(ssh -t garth@joseph.example 'cd /srv/app && exec "$SHELL" -l')
  end

  test "there is no command for anything but an absolute path" do
    assert SshCommand.command(nil) == nil
    assert SshCommand.command("relative/path") == nil
  end

  test "shell_quote/1 leaves plain words alone and single-quotes the rest" do
    assert SshCommand.shell_quote("garth@joseph.example") == "garth@joseph.example"
    assert SshCommand.shell_quote("a b") == "'a b'"
    assert SshCommand.shell_quote("it's") == ~s('it'\\''s')
    assert SshCommand.shell_quote("") == "''"
  end
end
