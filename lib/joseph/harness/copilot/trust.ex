defmodule Joseph.Harness.Copilot.Trust do
  @moduledoc """
  Marks a task's working directory as trusted in GitHub Copilot CLI's
  state file while the task runs, so that an agent launched there does
  not wait at "Confirm folder trust", and takes the mark away when the
  task ends.

  Copilot has `--trust-folder` only for a non-interactive run. For an
  interactive one, `copilot help config` says the folders a person
  trusted are kept in `trustedFolders` in `config.json` in Copilot's
  folder (`COPILOT_HOME`, or `.copilot` in the home directory), and that
  a folder below a trusted one is trusted too. Trust lets Copilot load a
  folder's repository hooks and MCP servers, so only the task's own
  directory is put there, never a folder above it: a later checkout under
  a trusted parent would be trusted with nobody asked, by Joseph's agents
  and by a person running Copilot there too.

  Earlier versions trusted the folders that hold every task (the
  workspaces, the scratch areas, the named workspaces). `ensure/3` takes
  such an entry out when it is given it in `:revoke`.

  Copilot manages that file itself and begins it with lines of `//`
  comments, which are kept, as are every other key and the order of the
  keys. Changes are made one at a time (a lock for each file), and each is
  written beside the file and renamed over it. Copilot itself writes the
  file too, without that lock, so a change Copilot makes at the same
  moment as one of these can still be lost.
  """

  alias Jason.OrderedObject

  @doc "The state file Copilot reads."
  def config_file, do: Path.join(Joseph.Harness.Copilot.Transcript.home(), "config.json")

  @doc """
  Makes sure `dir` is trusted: an entry of its own is added unless a
  person has trusted it or a folder above it already. Entries in
  `:revoke` (folders an earlier version trusted) are taken out first.
  Nothing is written when nothing changes. A state file that cannot be
  read as JSON is left untouched and is an error.
  """
  def ensure(dir, file \\ config_file(), opts \\ []) do
    dir = Path.expand(dir)
    revoke = opts |> Keyword.get(:revoke, []) |> Enum.map(&Path.expand/1)

    update(file, fn folders ->
      folders = Enum.reject(folders, &(is_binary(&1) and normal(&1) in revoke))
      if Enum.any?(folders, &within?(dir, &1)), do: folders, else: folders ++ [dir]
    end)
  end

  # Whether `folder` trusts `dir`: it is `dir` or a folder above it, which
  # a person put there, since `:revoke` has taken out the ones Joseph did.
  defp within?(dir, folder) when is_binary(folder) do
    folder = normal(folder)
    dir == folder or String.starts_with?(dir, String.trim_trailing(folder, "/") <> "/")
  end

  defp within?(_dir, _folder), do: false

  @doc """
  Takes `dir` out of the trusted folders, if it is there as an entry of
  its own. Folders above it are left alone.
  """
  def release(dir, file \\ config_file()) do
    dir = Path.expand(dir)
    update(file, fn folders -> Enum.reject(folders, &(is_binary(&1) and normal(&1) == dir)) end)
  end

  defp normal(folder), do: folder |> String.trim_trailing("/") |> Path.expand()

  # Reads the file, changes its folders and writes it back, one change to
  # a file at a time, and only when the folders changed.
  defp update(file, change) do
    lock = {{__MODULE__, Path.expand(file)}, self()}

    :global.trans(
      lock,
      fn ->
        with {:ok, comments, config} <- read(file) do
          folders = List.wrap(config["trustedFolders"])
          changed = change.(folders)

          cond do
            changed == folders -> :ok
            config["trustedFolders"] == nil and changed == [] -> :ok
            true -> write(file, comments, put_in(config, ["trustedFolders"], changed))
          end
        end
      end,
      [node()]
    )
  end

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
