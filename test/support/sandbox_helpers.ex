defmodule Joseph.SandboxHelpers do
  @moduledoc """
  For tests of the sandbox (`Joseph.Sandbox`): where bubblewrap is, a
  sandbox set up for one test, and a policy that turns it on.
  """

  @doc "The path of bubblewrap on this machine, or `nil`."
  def bwrap, do: System.find_executable("bwrap")

  @doc """
  Whether bubblewrap can make a sandbox here. It cannot where a process
  may not make a user namespace, as inside some build sandboxes.
  """
  def usable? do
    case bwrap() do
      nil ->
        false

      path ->
        args = ["--unshare-user", "--unshare-pid", "--ro-bind", "/", "/", "--", "true"]
        match?({_output, 0}, System.cmd(path, args, stderr_to_stdout: true))
    end
  end

  @doc """
  Sets the sandbox up for the test with `settings` (those of
  `config :joseph, Joseph.Sandbox`), and takes it down afterwards with
  the sandboxes the test made. The Nix daemon is not asked whether it
  trusts the user, so its socket stays out, unless `:nix` names a
  program to ask. A `CLAUDE_CONFIG_DIR` of whoever runs the tests is out
  of the way for as long, so that no test reads their settings.
  """
  def set_up(settings \\ []) do
    settings = settings |> Keyword.put_new(:command, bwrap()) |> Keyword.put_new(:nix, false)
    Application.put_env(:joseph, Joseph.Sandbox, settings)

    if dir = System.get_env("CLAUDE_CONFIG_DIR") do
      System.delete_env("CLAUDE_CONFIG_DIR")
      ExUnit.Callbacks.on_exit(fn -> System.put_env("CLAUDE_CONFIG_DIR", dir) end)
    end

    # The tests run with no MCP listener, and a sandbox needs to know
    # where the tasks' socket is, so the test says what a listener would.
    # A test that starts a server afterwards gets that server's own.
    unless Joseph.MCP.tasks_socket_path() do
      socket = Path.join([System.tmp_dir!(), "joseph-test", "mcp", "tasks", "mcp.sock"])
      File.mkdir_p!(Path.dirname(socket))
      Joseph.MCP.TasksSocket.offer(socket)
      ExUnit.Callbacks.on_exit(&Joseph.MCP.TasksSocket.withdraw/0)
    end

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:joseph, Joseph.Sandbox)
      File.rm_rf!(Joseph.Paths.get(:sandboxes))
    end)
  end

  @doc "Writes a policy with `yaml` as its front matter, removed after the test."
  def write_policy(yaml) do
    File.mkdir_p!(Joseph.Paths.get(:config))
    File.write!(Joseph.Policy.path(), "---\n#{yaml}\n---\n\n# Guidance\n\nDelegate.\n")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
  end

  @doc "The pairs of `option`'s two values in bubblewrap's options `args`."
  def pairs(args, option) do
    args
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.flat_map(fn
      [^option, from, to] -> [{from, to}]
      _ -> []
    end)
  end
end
