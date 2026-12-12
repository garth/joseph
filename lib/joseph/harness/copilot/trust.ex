defmodule Joseph.Harness.Copilot.Trust do
  @moduledoc """
  Marks a task's working directory as trusted in GitHub Copilot CLI's
  state file while the task needs it, so that an agent launched there
  does not wait at "Confirm folder trust", and takes the mark away when
  no task needs it any more.

  Copilot has `--trust-folder` only for a non-interactive run. For an
  interactive one, `copilot help config` says the folders a person
  trusted are kept in `trustedFolders` in `config.json` in Copilot's
  folder (`COPILOT_HOME`, or `.copilot` in the home directory), and that
  a folder below a trusted one is trusted too. Trust lets Copilot load a
  folder's repository hooks and MCP servers, so only the task's own
  directory is put there, never a folder above it: a later checkout under
  a trusted parent would be trusted with nobody asked, by Joseph's agents
  and by a person running Copilot there too.

  ## What is Joseph's

  Joseph takes out only what it put in. A ledger beside the state file,
  `joseph-trust.json`, names each folder Joseph added and the sessions
  holding it (`acquire/4`). A folder a person trusted, or one under a
  folder a person trusted, is never added or recorded, so it is never
  taken out. When the last session holding a folder lets go of it
  (`release/3`), or has closed, the entry goes from the state file and
  then from the ledger. The ledger is kept with the state file, so it
  outlives a restart of the machine as the entries do.

  Earlier versions trusted the folders that hold every task (the
  workspaces, the scratch areas, the named workspaces) and kept no
  record. Those entries, given as `:legacy`, are taken out once, the
  first time a ledger is made for the state file, and the log says so.
  A person who had trusted one of those folders themselves would lose
  that entry then too.

  ## How the files are written

  Copilot manages the state file itself and begins it with lines of `//`
  comments, which are kept, as are every other key and the order of the
  keys. Changes are made one at a time (a lock for each state file), and
  each file is written beside itself with `Joseph.PrivateFile` and
  renamed over it. Copilot itself writes the state file too, without that
  lock, so a change Copilot makes at the same moment as one of these can
  still be lost. The ledger is written before the state file when a
  folder is added, and after it when one is taken out, so a write that
  fails leaves the ledger naming every folder Joseph may have added.
  """

  require Logger

  alias Jason.OrderedObject

  @doc "The state file Copilot reads."
  def config_file, do: Path.join(Joseph.Harness.Copilot.Transcript.home(), "config.json")

  @doc "The ledger of the folders Joseph added to the state file `file`."
  def ledger_file(file \\ config_file()), do: Path.join(Path.dirname(file), "joseph-trust.json")

  @doc """
  Makes sure `dir` is trusted while `holder` (a session's ID) needs it.
  Nothing is added when a person has trusted it or a folder above it.

  Options:

    * `:legacy`, folders earlier versions trusted, taken out the first
      time a ledger is made
    * `:alive?`, a function that says whether a holder still needs its
      folders; those that do not are let go of, and a folder that no
      holder needs any more is taken out. Without it every holder counts

  A state file or ledger that cannot be read as JSON is left untouched
  and is an error.
  """
  def acquire(dir, holder, file \\ config_file(), opts \\ []) when is_binary(holder) do
    dir = normal(dir)
    # The holder asking is alive, whether or not its agent has started.
    alive? = Keyword.get(opts, :alive?, fn _holder -> true end)
    opts = Keyword.put(opts, :alive?, &(&1 == holder or alive?.(&1)))

    update(file, opts, fn folders, ledger ->
      held = ledger["folders"]

      cond do
        Map.has_key?(held, dir) ->
          folders = if dir in Enum.map(folders, &normal/1), do: folders, else: folders ++ [dir]
          holders = Enum.uniq(held[dir] ++ [holder])
          {folders, put_in(ledger, ["folders", dir], holders)}

        Enum.any?(folders, &within?(dir, &1)) ->
          {folders, ledger}

        true ->
          {folders ++ [dir], put_in(ledger, ["folders", dir], [holder])}
      end
    end)
  end

  @doc """
  Lets go of every folder `holder` held, and takes out of the state file
  each one Joseph added that no holder needs any more. Takes `:alive?` as
  `acquire/4` does. Folders a person trusted are left alone.
  """
  def release(holder, file \\ config_file(), opts \\ []) when is_binary(holder) do
    if File.exists?(ledger_file(file)) do
      update(file, opts, fn folders, ledger ->
        held = Map.new(ledger["folders"], fn {dir, holders} -> {dir, holders -- [holder]} end)
        {folders, put_in(ledger, ["folders"], held)}
      end)
    else
      :ok
    end
  end

  # Whether `folder` trusts `dir`: it is `dir` or a folder above it.
  defp within?(dir, folder) when is_binary(folder) do
    folder = normal(folder)
    dir == folder or String.starts_with?(dir, String.trim_trailing(folder, "/") <> "/")
  end

  defp within?(_dir, _folder), do: false

  defp normal(folder) when is_binary(folder),
    do: folder |> String.trim_trailing("/") |> Path.expand()

  defp normal(folder), do: folder

  # Reads both files, changes them and writes back what changed, one
  # change to a state file at a time. After `change`, holders that are
  # gone are let go of and the folders no holder needs are taken out.
  defp update(file, opts, change) do
    lock = {{__MODULE__, Path.expand(file)}, self()}
    ledger_path = ledger_file(file)
    alive? = Keyword.get(opts, :alive?, fn _holder -> true end)

    :global.trans(
      lock,
      fn ->
        with {:ok, ledger} <- read_ledger(ledger_path),
             {:ok, comments, config} <- read(file) do
          folders = List.wrap(config["trustedFolders"])
          {migrated, new_ledger} = migrate(folders, ledger, Keyword.get(opts, :legacy, []), file)
          {changed, new_ledger} = change.(migrated, new_ledger)
          {changed, new_ledger} = settle(changed, new_ledger, alive?)

          save(file, comments, config, {folders, changed}, ledger_path, {ledger, new_ledger})
        end
      end,
      [node()]
    )
  end

  # The first time a ledger is made, the folders earlier versions added
  # are taken out.
  defp migrate(folders, %{"legacy_removed" => true} = ledger, _legacy, _file),
    do: {folders, ledger}

  defp migrate(folders, ledger, legacy, file) do
    legacy = Enum.map(legacy, &normal/1)
    {removed, kept} = Enum.split_with(folders, &(is_binary(&1) and normal(&1) in legacy))

    if removed != [] do
      Logger.info(
        "Took out the folders an earlier version of Joseph trusted in #{file}: " <>
          Enum.join(removed, ", ")
      )
    end

    {kept, Map.put(ledger, "legacy_removed", true)}
  end

  # Lets go of holders that are gone and takes out of the state file each
  # folder Joseph added that nobody holds any more.
  defp settle(folders, ledger, alive?) do
    held =
      for {dir, holders} <- ledger["folders"], into: %{} do
        {dir, Enum.filter(holders, alive?)}
      end

    {free, held} = Enum.split_with(held, fn {_dir, holders} -> holders == [] end)
    free = Enum.map(free, &elem(&1, 0))
    folders = Enum.reject(folders, &(is_binary(&1) and normal(&1) in free))
    {folders, Map.put(ledger, "folders", Map.new(held))}
  end

  # The ledger is written first while it names every folder Joseph may
  # have in the state file (the old ones and the new), then the state
  # file, then the ledger as it ends.
  defp save(file, comments, config, {folders, changed}, ledger_path, {ledger, new_ledger}) do
    interim =
      Map.update!(new_ledger, "folders", fn held ->
        Map.merge(Map.new(ledger["folders"], fn {dir, _} -> {dir, []} end), held)
      end)

    with :ok <- write_ledger(ledger_path, ledger, interim),
         :ok <- write_config(file, comments, config, folders, changed) do
      write_ledger(ledger_path, interim, new_ledger)
    end
  end

  defp write_ledger(_path, same, same), do: :ok

  defp write_ledger(path, _before, ledger) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- Joseph.PrivateFile.write(path, Jason.encode_to_iodata!(ledger, pretty: true)) do
      :ok
    else
      {:error, reason} -> {:error, {:copilot_trust_ledger, path, reason}}
    end
  end

  defp write_config(_file, _comments, _config, same, same), do: :ok

  defp write_config(file, comments, config, _folders, changed) do
    if config["trustedFolders"] == nil and changed == [],
      do: :ok,
      else: write(file, comments, put_in(config, ["trustedFolders"], changed))
  end

  defp read_ledger(path) do
    empty = %{"version" => 1, "folders" => %{}}

    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"folders" => %{} = folders} = ledger} ->
            folders =
              for {dir, holders} <- folders, is_binary(dir), into: %{} do
                {dir, for(holder <- List.wrap(holders), is_binary(holder), do: holder)}
              end

            {:ok, %{ledger | "folders" => folders}}

          {:ok, _other} ->
            {:error, {:copilot_trust_ledger, path, :not_a_ledger}}

          {:error, reason} ->
            {:error, {:copilot_trust_ledger, path, reason}}
        end

      {:error, :enoent} ->
        {:ok, empty}

      {:error, reason} ->
        {:error, {:copilot_trust_ledger, path, reason}}
    end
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
  # read it, from the moment it is made.
  defp write(file, comments, config) do
    text =
      Enum.map(comments, &[&1, "\n"]) ++ [Jason.encode_to_iodata!(config, pretty: true), "\n"]

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- Joseph.PrivateFile.write(file, text) do
      :ok
    else
      {:error, reason} -> {:error, {:copilot_config, file, reason}}
    end
  end
end
