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
  # half a file. The file holds account details, so only the owner may read it.
  defp write(file, config) do
    temp = "#{file}.joseph-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(temp, Jason.encode_to_iodata!(config, pretty: true)),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, file) do
      :ok
    else
      {:error, reason} ->
        File.rm(temp)
        {:error, {:claude_config, file, reason}}
    end
  end
end
