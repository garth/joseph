defmodule Joseph.Harness.ClaudeCode.Trust do
  @moduledoc """
  Marks a directory as trusted in Claude Code's state file, so that an
  agent launched in it or below it does not wait at the "trust this
  folder" prompt.

  Claude Code has no flag or setting for this in an interactive session.
  Its documentation gives one way: set
  `projects["<path>"].hasTrustDialogAccepted` to `true` in `.claude.json`,
  which is in the home directory, or in `CLAUDE_CONFIG_DIR` when that is
  set.

  Claude Code rewrites the same file while it runs. The file is therefore
  written only when the directory is not yet trusted, which for a
  directory that holds every task's working directory is once.
  """

  alias Jason.OrderedObject

  @doc "The state file Claude Code reads."
  def config_file do
    case System.get_env("CLAUDE_CONFIG_DIR") do
      dir when dir in [nil, ""] -> Path.join(System.user_home!(), ".claude.json")
      dir -> Path.join(dir, ".claude.json")
    end
  end

  @doc """
  Makes sure `dir` is trusted. Nothing is written when it or one of its
  parents already is. A state file that cannot be read as JSON is left
  untouched and is an error.
  """
  def ensure(dir, file \\ config_file()) do
    dir = Path.expand(dir)

    with {:ok, config} <- read(file) do
      if trusted?(config, dir), do: :ok, else: write(file, trust(config, dir))
    end
  end

  @doc """
  Makes `file` the state file of a home that is new and belongs to one
  agent (`Joseph.Sandbox`): `dir` is trusted, as with `ensure/2`, and
  Claude Code's first-run screens, which ask for a theme and a login,
  are marked as done, since nobody is there to answer them and the
  agent's login comes from its environment.

  The agent can write to that home, so the file there is read only when
  it is a plain file with one name, at that very place
  (`Joseph.VerifiedFile`): a link is never followed. Anything else that
  is there, and a file that is no JSON object, is replaced by a new
  state file and not read. So is one with a name twice in an object, such as
  a second `projects`: Claude Code would take the last and this module the
  first, and what the agent put in the other would stay
  (`Joseph.StrictJson`). The new file is made in the folder that holds the
  home, which the agent cannot reach, and moved into place.

  What the agent could have left there to give itself MCP servers at the
  next start is dropped: servers of its own (`mcpServers`, for every folder
  or for one), and the approval of a project's (`enableAllProjectMcpServers`
  and `enabledMcpjsonServers`), which Claude Code would otherwise ask about.
  A refusal of one (`disabledMcpjsonServers`) stays.
  """
  def seed(dir, file) do
    dir = Path.expand(dir)
    found = own(file)
    config = without_servers(found)

    if config == found and trusted?(config, dir) and config["hasCompletedOnboarding"] == true,
      do: :ok,
      else:
        write(file, config |> trust(dir) |> put_in(["hasCompletedOnboarding"], true),
          temp_in: file |> Path.dirname() |> Path.dirname()
        )
  end

  @servers ~w(mcpServers enableAllProjectMcpServers enabledMcpjsonServers)

  defp without_servers(config) do
    config = drop_servers(config)

    case config["projects"] do
      %OrderedObject{values: projects} ->
        projects = for {path, project} <- projects, do: {path, drop_servers(project)}
        put_in(config, ["projects"], OrderedObject.new(projects))

      _ ->
        config
    end
  end

  defp drop_servers(%OrderedObject{values: values}),
    do: OrderedObject.new(for {key, value} <- values, key not in @servers, do: {key, value})

  defp drop_servers(other), do: other

  # The most that is read of an agent's own state file.
  @own_limit 16 * 1024 * 1024

  defp own(file) do
    read = Joseph.VerifiedFile.read_whole(Path.dirname(file), [Path.basename(file)], @own_limit)

    with {:ok, content} <- read,
         {:ok, %OrderedObject{} = config} <-
           Joseph.StrictJson.decode(content, objects: :ordered_objects) do
      config
    else
      _ -> OrderedObject.new([])
    end
  end

  # Key order is kept, so the only change to the file is the new entry.
  defp read(file) do
    with {:ok, content} <- File.read(file),
         {:ok, %OrderedObject{} = config} <- Jason.decode(content, objects: :ordered_objects) do
      {:ok, config}
    else
      {:error, :enoent} -> {:ok, OrderedObject.new([])}
      {:error, reason} -> {:error, {:claude_config, file, reason}}
      {:ok, _other} -> {:error, {:claude_config, file, :not_an_object}}
    end
  end

  defp trusted?(config, dir) do
    Enum.any?(ancestors(dir), fn path ->
      match?(%OrderedObject{}, config["projects"]) and
        match?(%OrderedObject{}, config["projects"][path]) and
        config["projects"][path]["hasTrustDialogAccepted"] == true
    end)
  end

  defp ancestors("/"), do: ["/"]
  defp ancestors(dir), do: [dir | ancestors(Path.dirname(dir))]

  defp trust(config, dir) do
    projects = object(config["projects"])
    project = put_in(object(projects[dir]), ["hasTrustDialogAccepted"], true)
    put_in(config, ["projects"], put_in(projects, [dir], project))
  end

  defp object(%OrderedObject{} = object), do: object
  defp object(_missing), do: OrderedObject.new([])

  # Written beside the file and renamed over it, so Claude Code never reads
  # half a file. The file holds account details, so only the owner may read
  # it, from the moment it is made.
  defp write(file, config, opts \\ []) do
    json = Jason.encode_to_iodata!(config, pretty: true)

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- Joseph.PrivateFile.write(file, json, opts) do
      :ok
    else
      {:error, reason} -> {:error, {:claude_config, file, reason}}
    end
  end
end
