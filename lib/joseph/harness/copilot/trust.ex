defmodule Joseph.Harness.Copilot.Trust do
  @moduledoc """
  Marks a folder as trusted in GitHub Copilot CLI's state file, so that an
  agent launched in it or below it does not wait at "Confirm folder
  trust".

  Copilot has `--trust-folder` only for a non-interactive run. For an
  interactive one, `copilot help config` says the folders a person
  trusted are kept in `trustedFolders` in `config.json` in Copilot's
  folder (`COPILOT_HOME`, or `.copilot` in the home directory), and that
  a folder below a trusted one is trusted too.

  Copilot manages that file itself and begins it with lines of `//`
  comments, which are kept. It is written only when the folder is not yet
  trusted, which for the folder that holds every task's working
  directory is once.
  """

  alias Jason.OrderedObject

  @doc "The state file Copilot reads."
  def config_file, do: Path.join(Joseph.Harness.Copilot.Transcript.home(), "config.json")

  @doc """
  Makes sure `dir` is trusted. Nothing is written when it or one of its
  parents already is. A state file that cannot be read as JSON is left
  untouched and is an error.
  """
  def ensure(dir, file \\ config_file()) do
    dir = Path.expand(dir)

    with {:ok, comments, config} <- read(file) do
      folders = List.wrap(config["trustedFolders"])

      if Enum.any?(folders, &within?(dir, &1)),
        do: :ok,
        else: write(file, comments, put_in(config, ["trustedFolders"], folders ++ [dir]))
    end
  end

  defp within?(dir, folder) when is_binary(folder) do
    folder = String.trim_trailing(folder, "/")
    dir == folder or String.starts_with?(dir, folder <> "/") or folder == ""
  end

  defp within?(_dir, _folder), do: false

  # Key order is kept, so the only change to the file is the new entry.
  defp read(file) do
    case File.read(file) do
      {:ok, content} ->
        {comments, body} =
          content
          |> String.split("\n")
          |> Enum.split_while(&String.starts_with?(String.trim_leading(&1), "//"))

        case Jason.decode(Enum.join(body, "\n"), objects: :ordered_objects) do
          {:ok, %OrderedObject{} = config} -> {:ok, comments, config}
          {:ok, _other} -> {:error, {:copilot_config, file, :not_an_object}}
          {:error, reason} -> {:error, {:copilot_config, file, reason}}
        end

      {:error, :enoent} ->
        {:ok, [], OrderedObject.new([])}

      {:error, reason} ->
        {:error, {:copilot_config, file, reason}}
    end
  end

  # Written beside the file and renamed over it, so Copilot never reads
  # half a file. The file holds account details, so only the owner may
  # read it.
  defp write(file, comments, config) do
    temp = "#{file}.joseph-#{System.unique_integer([:positive])}"

    text =
      Enum.map(comments, &[&1, "\n"]) ++ [Jason.encode_to_iodata!(config, pretty: true), "\n"]

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(temp, text),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, file) do
      :ok
    else
      {:error, reason} ->
        File.rm(temp)
        {:error, {:copilot_config, file, reason}}
    end
  end
end
