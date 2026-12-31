defmodule Joseph.SandboxInside do
  @moduledoc """
  For tests that start a stand-in for an agent's command in the sandbox,
  in a real tmux, and have it look around from the inside
  (`Joseph.Sandbox`). Every folder is the test's own, the user's home
  included, and every secret in them is invented.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness.Tmux
  alias Joseph.Workspaces

  @doc """
  A sandboxed task on a branch of a repository of the test's own, with
  the sandbox set up (`settings` are those of `config :joseph,
  Joseph.Sandbox`) and `files`, a map of names to texts, in what stands
  in for the user's home. Gives `:dir`, `:home`, `:bin` (a folder the
  policy gives every sandboxed task, for the stand-in), `:session` and
  `:settings`.
  """
  def task(files, settings \\ []) do
    dir = Path.join(System.tmp_dir!(), "joseph-test/sbx-#{System.unique_integer([:positive])}")
    source = Path.join(dir, "app")
    bin = Path.join(dir, "bin")
    home = Path.join(dir, "home")
    for path <- [source, bin, home], do: File.mkdir_p!(path)

    git!(source, ["init", "--quiet", "--initial-branch", "main"])

    git!(
      source,
      ~w(-c user.name=Test -c user.email=test@example.com commit --quiet --allow-empty -m first)
    )

    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(home, name)))
      File.write!(Path.join(home, name), text)
    end

    socket = Path.join(dir, "mcp/mcp.sock")
    File.mkdir_p!(Path.dirname(socket))
    Application.put_env(:joseph, :repos, %{"app" => source})
    Application.put_env(:joseph, Joseph.MCP, socket: socket)

    # The sandbox is set up first: a server without one has no tasks'
    # socket to listen on.
    settings = Keyword.put(settings, :user_home, home)
    set_up(settings)
    start_supervised!({Joseph.MCP.Server, socket: socket})
    write_policy("sandbox:\n  folders:\n    all:\n      - #{bin}\n")

    # The task works in a repository of its own, which the server makes
    # with git confined.
    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, bwrap())

    {:ok, workspace} =
      Workspaces.create(%{type: "repo", repo: "app", branch: "task-inside"}, sandbox: true)

    session =
      create_session(%{workspace_id: workspace.id})
      |> Ecto.Changeset.change(sandbox: true)
      |> Joseph.Repo.update!()

    on_exit(fn ->
      Tmux.kill(session)

      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      for key <- [:repos, Joseph.MCP], do: Application.delete_env(:joseph, key)
      File.rm_rf!(dir)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Workspaces.Copy.root())
      File.rm_rf!(Joseph.Files.dir(session.id))
      File.rm_rf!(Path.join(Joseph.Paths.get(:runtime), session.id))
    end)

    %{dir: dir, home: home, bin: bin, session: session, settings: settings}
  end

  @doc """
  Whether a systemd scope with a memory limit can be made here, as the
  sandbox's limit needs (`Joseph.Sandbox.scope/0`). It cannot where the
  user has no systemd manager.
  """
  def scope? do
    script = Joseph.Sandbox.scope_setup() <> ~s(exec "$@")
    args = ~w(systemd-run --user --scope --quiet --collect -p MemoryMax=64M -- true)

    System.find_executable("systemd-run") != nil and
      match?({_output, 0}, System.cmd("sh", ["-c", script, "sh" | args], stderr_to_stdout: true))
  end

  @doc """
  What systemd says of each scope the user has that is described as a
  sandboxed task is: a map with its `"Description"`, `"Slice"` and
  `"TasksMax"`, and `:line`, the line it has in the list of units, which
  is where a description shows.
  """
  def scopes do
    for line <- systemctl(~w(list-units --type=scope --no-legend --plain --full)),
        line =~ "Joseph sandboxed task" do
      [unit | _rest] = String.split(line)

      ["show", unit, "-p", "Description", "-p", "Slice", "-p", "TasksMax"]
      |> systemctl()
      |> Map.new(fn property -> property |> String.split("=", parts: 2) |> List.to_tuple() end)
      |> Map.put(:line, line)
    end
  end

  defp systemctl(args) do
    script = Joseph.Sandbox.scope_setup() <> ~s(exec "$@")
    {output, 0} = System.cmd("sh", ["-c", script, "sh", "systemctl", "--user" | args])
    String.split(output, "\n", trim: true)
  end

  @doc "Writes the stand-in `script` as the command `path`."
  def stand_in(path, script) do
    File.write!(path, script)
    File.chmod!(path, 0o755)
  end

  @doc """
  The lines the stand-in wrote to `probe` in the task's files folder,
  once it has.
  """
  def probe(session) do
    path = Path.join(Joseph.Files.dir(session.id), "probe")

    wait_for(fn ->
      case File.read(path) do
        {:ok, text} when text != "" -> String.split(text, "\n", trim: true)
        _ -> nil
      end
    end) ||
      ExUnit.Assertions.flunk("the stand-in never reported: #{inspect(Tmux.capture(session))}")
  end

  @doc "What follows `prefix` on the line of `lines` that begins with it."
  def line(lines, prefix) do
    Enum.find_value(lines, fn line ->
      if String.starts_with?(line, prefix), do: String.replace_prefix(line, prefix, "")
    end)
  end

  @doc "Waits, for 20 seconds at most, until `fun` gives something."
  def wait_for(fun, attempts \\ 400) do
    case fun.() do
      falsy when falsy in [nil, false] and attempts > 0 ->
        Process.sleep(50)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  @doc "A shell word for `text`."
  def quoted(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
end
