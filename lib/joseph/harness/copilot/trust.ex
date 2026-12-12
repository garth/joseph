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
  taken out. A folder under one that Joseph added for another task gets
  an entry of its own, so it stays trusted when that task stops. When the
  last session holding a folder lets go of it (`release/3`), or has
  closed, the entry goes from the state file and then from the ledger,
  which remembers it as released. The ledger is kept with the state file,
  so it outlives a restart of the machine as the entries do.

  Earlier versions trusted the folders that hold every task (the
  workspaces, the scratch areas, the named workspaces) and kept no
  record. Those entries, given as `:legacy`, are taken out the first time
  a ledger is made for the state file, and the log says so; the ledger
  marks them gone only once the state file has been written without them.
  A person who had trusted one of those folders themselves loses that
  entry too: whose it was cannot be told, and trust is taken away when in
  doubt.

  ## How the files are written

  Copilot manages the state file itself and begins it with lines of `//`
  comments, which are kept, as are every other key and the order of the
  keys. Changes are made one at a time (a lock for each state file), and
  each file is written beside itself with `Joseph.PrivateFile` and
  renamed over it. The ledger is written before the state file when a
  folder is added, and after it when one is taken out, so a write that
  fails leaves the ledger naming every folder Joseph may have added, and
  nothing trusted more broadly than before.

  Copilot writes the state file too, without that lock. So the state file
  is replaced only while it is still as it was read, and read back after;
  when it changed under the write, the change is made again from what it
  holds then (three tries). Two gaps remain: a write of Copilot's that
  lands in the moment between that check and the rename is lost, and a
  Copilot that read the file before a folder was taken out can write the
  entry back later. Such an entry is taken out again at the next change
  Joseph makes, since the ledger remembers the folder as released while it
  is in the state file or on the disk; a person who trusts a released
  folder again by hand loses that entry the same way.

  A ledger that cannot be read whole (not JSON, or an entry that is not a
  folder with a list of holders) is an error and nothing is written, so a
  grant a session still holds is never dropped by a guess.
  """

  require Logger

  alias Jason.OrderedObject

  @doc "The state file Copilot reads."
  def config_file, do: Path.join(Joseph.Harness.Copilot.Transcript.home(), "config.json")

  @doc "The ledger of the folders Joseph added to the state file `file`."
  def ledger_file(file \\ config_file()), do: Path.join(Path.dirname(file), "joseph-trust.json")

  @doc """
  Makes sure `dir` is trusted while `holder` (a session's ID) needs it.
  Nothing is added when a person has trusted it or a folder above it. A
  folder above it that Joseph added does not count: that entry goes when
  its own holders let go, so `dir` gets an entry of its own.

  Options:

    * `:legacy`, folders earlier versions trusted, taken out the first
      time a ledger is made
    * `:alive?`, a function that says whether a holder still needs its
      folders; those that do not are let go of, and a folder that no
      holder needs any more is taken out. Without it every holder counts
    * `:write`, the function that writes a file, as `Joseph.PrivateFile.write/3`
      does (for tests)

  A state file or ledger that cannot be read as JSON, or a ledger with an
  entry that is not a folder and a list of holders, is left untouched and
  is an error, since dropping what cannot be read could let go of a grant
  a session still holds.
  """
  def acquire(dir, holder, file \\ config_file(), opts \\ []) when is_binary(holder) do
    dir = normal(dir)
    # The holder asking is alive, whether or not its agent has started.
    alive? = Keyword.get(opts, :alive?, fn _holder -> true end)
    opts = Keyword.put(opts, :alive?, &(&1 == holder or alive?.(&1)))

    update(file, opts, fn folders, ledger ->
      held = ledger["folders"]
      ours = Map.keys(held) ++ ledger["released"]
      person? = Enum.any?(folders, &(within?(dir, &1) and normal(&1) not in ours))

      if person? and not Map.has_key?(held, dir) do
        {folders, ledger}
      else
        folders = if dir in Enum.map(folders, &normal/1), do: folders, else: folders ++ [dir]

        ledger =
          ledger
          |> put_in(["folders", dir], Enum.uniq(Map.get(held, dir, []) ++ [holder]))
          |> Map.update!("released", &List.delete(&1, dir))

        {folders, ledger}
      end
    end)
  end

  @doc """
  Lets go of every folder `holder` held, and takes out of the state file
  each one Joseph added that no holder needs any more. Takes `:alive?` and
  `:write` as `acquire/4` does. Folders a person trusted are left alone.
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

  # How many times a change is tried when the state file changes under it.
  @attempts 3

  # Reads both files, changes them and writes back what changed, one
  # change to a state file at a time. After `change`, holders that are
  # gone are let go of, the folders no holder needs are taken out, and so
  # are folders Joseph took out before that have come back.
  defp update(file, opts, change) do
    lock = {{__MODULE__, Path.expand(file)}, self()}
    :global.trans(lock, fn -> attempt(file, opts, change, @attempts) end, [node()])
  end

  defp attempt(file, opts, change, tries) do
    ledger_path = ledger_file(file)
    alive? = Keyword.get(opts, :alive?, fn _holder -> true end)

    with {:ok, ledger} <- read_ledger(ledger_path),
         {:ok, original, comments, config} <- read(file) do
      folders = List.wrap(config["trustedFolders"])
      {migrated, new_ledger} = migrate(folders, ledger, Keyword.get(opts, :legacy, []), file)
      {changed, new_ledger} = change.(migrated, new_ledger)
      {changed, new_ledger} = settle(changed, ledger, new_ledger, alive?, file)
      files = %{file: file, original: original, comments: comments, config: config}
      write = Keyword.get(opts, :write, &Joseph.PrivateFile.write/3)

      case save(files, {folders, changed}, ledger_path, {ledger, new_ledger}, write) do
        :ok ->
          :ok

        {:error, :changed} when tries > 1 ->
          attempt(file, opts, change, tries - 1)

        {:error, :changed} ->
          {:error, {:copilot_config, file, :changed}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The first time a ledger is made, the folders earlier versions added
  # are taken out. The ledger says so only once the state file has been
  # written without them (see `save/5`).
  defp migrate(folders, %{"legacy_removed" => true} = ledger, _legacy, _file),
    do: {folders, ledger}

  defp migrate(folders, ledger, legacy, file) do
    legacy = Enum.map(legacy, &normal/1)
    {removed, kept} = Enum.split_with(folders, &(is_binary(&1) and normal(&1) in legacy))

    if removed != [] do
      Logger.info(
        "Taking out the folders an earlier version of Joseph trusted in #{file}: " <>
          Enum.join(removed, ", ")
      )
    end

    {kept, Map.put(ledger, "legacy_removed", true)}
  end

  # Lets go of holders that are gone and takes out of the state file each
  # folder Joseph added that nobody holds any more. Each one taken out is
  # remembered as released: Copilot writes the state file too, and a
  # Copilot that read it before can write the entry back later, so a
  # released folder found in it again, which nobody holds, is taken out
  # again. A released folder that is neither in the state file nor on the
  # disk is forgotten.
  defp settle(folders, before, ledger, alive?, file) do
    held =
      for {dir, holders} <- ledger["folders"], into: %{} do
        {dir, Enum.filter(holders, alive?)}
      end

    {free, held} = Enum.split_with(held, fn {_dir, holders} -> holders == [] end)
    held = Map.new(held)
    free = Enum.map(free, &elem(&1, 0))
    released = Enum.uniq(ledger["released"] ++ free) -- Map.keys(held)

    back =
      for folder <- folders,
          is_binary(folder),
          normal(folder) in before["released"],
          not Map.has_key?(held, normal(folder)),
          do: folder

    if back != [] do
      Logger.warning(
        "Taking out again folders Joseph had taken out of #{file}, which came back: " <>
          Enum.join(back, ", ")
      )
    end

    folders = Enum.reject(folders, &(is_binary(&1) and normal(&1) in released))
    in_file = for folder <- folders, is_binary(folder), do: normal(folder)
    released = Enum.filter(released, &(&1 in in_file or File.exists?(&1)))

    {folders, ledger |> Map.put("folders", held) |> Map.put("released", released)}
  end

  # The ledger is written first while it names every folder Joseph may
  # have in the state file (the old ones and the new), then the state
  # file, then the ledger as it ends. Until the state file is written the
  # ledger keeps what it said before about the legacy folders and the
  # released ones, so a write that fails leaves nothing broader than
  # before. The state file is replaced only if it is still as it was read
  # (`{:error, :changed}` otherwise), and read back after.
  defp save(files, {folders, changed}, ledger_path, {ledger, new_ledger}, write) do
    interim =
      new_ledger
      |> Map.update!("folders", fn held ->
        Map.merge(Map.new(ledger["folders"], fn {dir, _} -> {dir, []} end), held)
      end)
      |> Map.put("released", Enum.uniq(ledger["released"] ++ new_ledger["released"]))
      |> put_or_drop("legacy_removed", ledger["legacy_removed"])

    with :ok <- write_ledger(ledger_path, ledger, interim, write),
         :ok <- write_config(files, folders, changed, write),
         :ok <- kept?(files.file, folders, changed) do
      write_ledger(ledger_path, interim, new_ledger, write)
    end
  end

  defp put_or_drop(map, key, nil), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)

  defp write_ledger(_path, same, same, _write), do: :ok

  defp write_ledger(path, _before, ledger, write) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- write.(path, Jason.encode_to_iodata!(ledger, pretty: true), []) do
      :ok
    else
      {:error, reason} -> {:error, {:copilot_trust_ledger, path, reason}}
    end
  end

  defp write_config(_files, same, same, _write), do: :ok

  defp write_config(%{config: config} = files, _folders, changed, write) do
    if config["trustedFolders"] == nil and changed == [],
      do: :ok,
      else: write(files, put_in(config, ["trustedFolders"], changed), write)
  end

  # Whether the state file, read again, has the folders as they were
  # written: one that another writer changed at that moment is
  # `{:error, :changed}`, and the change is made again.
  defp kept?(_file, same, same), do: :ok

  defp kept?(file, _folders, changed) do
    case read(file) do
      {:ok, _text, _comments, config} ->
        now = config["trustedFolders"] |> List.wrap() |> Enum.map(&normal/1) |> Enum.sort()
        if now == changed |> Enum.map(&normal/1) |> Enum.sort(), do: :ok, else: {:error, :changed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_ledger(path) do
    empty = %{"version" => 1, "folders" => %{}, "released" => []}

    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{} = ledger} ->
            if ledger?(ledger),
              do: {:ok, Map.put_new(ledger, "released", [])},
              else: {:error, {:copilot_trust_ledger, path, :malformed}}

          {:ok, _other} ->
            {:error, {:copilot_trust_ledger, path, :malformed}}

          {:error, reason} ->
            {:error, {:copilot_trust_ledger, path, reason}}
        end

      {:error, :enoent} ->
        {:ok, empty}

      {:error, reason} ->
        {:error, {:copilot_trust_ledger, path, reason}}
    end
  end

  # A ledger as `acquire/4` writes it: every folder a path with a list of
  # holders, each a string; the released folders a list of paths; the
  # legacy mark `true` if there.
  defp ledger?(%{"folders" => %{} = folders} = ledger) do
    strings? = &(is_list(&1) and Enum.all?(&1, fn item -> is_binary(item) end))

    Enum.all?(folders, fn {dir, holders} ->
      String.starts_with?(dir, "/") and strings?.(holders)
    end) and
      strings?.(Map.get(ledger, "released", [])) and
      Map.get(ledger, "legacy_removed", true) in [true] and
      Enum.all?(Map.get(ledger, "released", []), &String.starts_with?(&1, "/"))
  end

  defp ledger?(_ledger), do: false

  # Key order is kept, so the only change to the file is the new entry.
  # The text as it was read comes back too, to tell whether the file has
  # changed before it is replaced.
  defp read(file) do
    case File.read(file) do
      {:ok, content} ->
        {comments, body} =
          content
          |> String.split("\n")
          |> Enum.split_while(&String.starts_with?(String.trim_leading(&1), "//"))

        case Jason.decode(Enum.join(body, "\n"), objects: :ordered_objects) do
          {:ok, %OrderedObject{} = config} -> {:ok, content, comments, config}
          {:ok, _other} -> {:error, {:copilot_config, file, :not_an_object}}
          {:error, reason} -> {:error, {:copilot_config, file, reason}}
        end

      {:error, :enoent} ->
        {:ok, nil, [], OrderedObject.new([])}

      {:error, reason} ->
        {:error, {:copilot_config, file, reason}}
    end
  end

  # Written beside the file and renamed over it, so Copilot never reads
  # half a file, and only while the file is still as it was read. The file
  # holds account details, so only the owner may read it, from the moment
  # it is made.
  defp write(%{file: file, original: original, comments: comments}, config, write) do
    text =
      Enum.map(comments, &[&1, "\n"]) ++ [Jason.encode_to_iodata!(config, pretty: true), "\n"]

    unchanged = fn ->
      case File.read(file) do
        {:ok, ^original} -> :ok
        {:error, :enoent} when is_nil(original) -> :ok
        _ -> {:error, :changed}
      end
    end

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- write.(file, text, before_rename: unchanged) do
      :ok
    else
      {:error, :changed} -> {:error, :changed}
      {:error, reason} -> {:error, {:copilot_config, file, reason}}
    end
  end
end
