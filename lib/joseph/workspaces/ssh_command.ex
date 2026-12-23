defmodule Joseph.Workspaces.SshCommand do
  @moduledoc """
  The command that opens a terminal in a workspace's folder over SSH, for
  the workspaces overlay's terminal button to copy:

      ssh -t garth@joseph.example 'cd /var/lib/joseph/workspaces/web && exec "$SHELL" -l'

  The web app opens no shell itself. The command runs in the user's own
  terminal and logs in with the user's own SSH key, so the button gives
  no one access they did not have already. A link
  could not do the same: macOS gives an `ssh://` link to Terminal.app,
  which logs in but does not change folder, Ghostty takes no such link,
  and Linux desktops have no handler for one by default.

  The destination is `config :joseph, :ssh_destination`, from
  `JOSEPH_SSH_DESTINATION`, which the NixOS module sets to the service's
  user at `services.joseph.host` unless `services.joseph.sshDestination`
  names another. Without it, the command names the web app's host alone
  and SSH logs in as the local user.

  The path is quoted twice: once for the shell on the server, which runs
  `cd`, and once for the user's shell, which runs `ssh`. Each time it is
  put in single quotes, with each single quote in it written `'\\''`, so a
  space, a `$` or a quote in a folder's name stays part of the name.
  """

  @doc "Where the command logs in: `user@host`, or a host alone."
  def destination do
    case Application.get_env(:joseph, :ssh_destination) do
      dest when is_binary(dest) and dest != "" -> dest
      _ -> JosephWeb.Endpoint.host()
    end
  end

  @doc """
  The command for `path`, an absolute folder on the server, or `nil` for
  anything else.
  """
  def command(path), do: command(path, destination())

  @doc false
  def command("/" <> _ = path, dest) when is_binary(dest) do
    remote = "cd #{shell_quote(path)} && exec \"$SHELL\" -l"
    "ssh -t #{shell_quote(dest)} #{shell_quote(remote)}"
  end

  def command(_path, _dest), do: nil

  @doc """
  `text` as one word for a POSIX shell: as it is when it holds nothing a
  shell reads specially, in single quotes otherwise.
  """
  def shell_quote(text) when is_binary(text) do
    if text =~ ~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/ do
      text
    else
      "'" <> String.replace(text, "'", "'\\''") <> "'"
    end
  end
end
