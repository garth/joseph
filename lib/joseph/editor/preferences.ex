defmodule Joseph.Editor.Preferences do
  @moduledoc """
  The user's preferences in the editor, kept on the server so that every
  browser has the same ones.

  The editor's page keeps them in the browser: another browser, or
  another device, starts with none. So a script on that page
  (`assets/js/editor_page.js`) exchanges them with this server, through
  `JosephWeb.EditorProxy.Preferences`. The files are those of VS Code's
  user folder, under the names it gives them: `settings.json`,
  `keybindings.json`, `tasks.json` and `snippets/<file>`. Nothing else
  is taken. Which folders are trusted, above all, stays in each browser.

  They are in the folder `config :joseph, :editor, preferences_dir:`
  names (`JOSEPH_EDITOR_PREFERENCES_DIR`; the NixOS module puts it in the
  editor's data folder). Without it nothing is kept here and each browser
  has its own, as the editor does by itself. Settings can hold a token
  and tasks are commands, so the folder has to be the server's own and
  closed to everyone else (`Joseph.Paths.own_dir/1`), and no text or name
  of a file is logged.

  ## Who wins

  The server's copy is the truth, and files are never merged. In
  `exchange/3` a browser sends each file it has and the version that came
  from (`base`), and the server decides about all of them in one step:

    * a file that comes from the version here replaces it, and one the
      browser has deleted since that version is deleted here;
    * a browser that has changed nothing takes what is here;
    * any other file loses to the one here, or to its deletion, and is
      first kept whole in the folder `kept`.

  A file that is deleted is kept there too. Nothing in `kept` is ever
  removed by the server. When it is full, a file that would have to go
  there is refused, and stays as it is on both sides.

  A file that is missing here was deleted only if the browser once agreed
  on it with this same store. So the folder holds `store.json`, with an
  ID made with the folder and a count of its changes. A browser that
  knows another ID, or a higher count, met a store that has since been
  lost or put back from an older copy: what it has then goes up again, or
  is kept.
  """

  alias Joseph.{Paths, PrivateFile}

  @files ~w(settings.json keybindings.json tasks.json)
  @snippet ~r/\Asnippets\/[^.\/\\\x00-\x1f\x7f][^\/\\\x00-\x1f\x7f]*\z/u
  # In bytes, as a file system counts. The usual limit is 255, and a name
  # in `kept`, or of a file being written, is up to 50 longer.
  @max_name 200
  @max_bytes 1_000_000
  @max_total 4_000_000
  @max_snippets 200
  @max_kept 1_000
  @max_kept_total 50_000_000
  # The version of a file that is not there.
  @gone "gone"
  # A few seconds. A lock held for longer is a disk that hangs.
  @lock_tries 4

  @doc "The folder the preferences are kept in, or `nil` when they are not."
  def dir do
    case Application.get_env(:joseph, :editor, [])[:preferences_dir] do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  @doc "Whether preferences are kept on the server."
  def enabled?, do: dir() != nil

  @doc "The most bytes one file may have."
  def max_bytes, do: @max_bytes

  @doc "The most bytes all the files may have together."
  def max_total, do: @max_total

  @doc "Whether `name` is a file that is kept: one of VS Code's three, or a snippet file."
  def name?(name) when name in @files, do: true

  def name?("snippets/" <> file = name) do
    byte_size(file) <= @max_name and String.valid?(name) and name =~ @snippet and
      String.ends_with?(name, [".json", ".code-snippets"])
  end

  def name?(_name), do: false

  @doc "Every file there is, as `{:ok, %{name => text}}`, or `{:error, reason}`."
  def all do
    with {:ok, files} <- locked(&load/1),
         do: {:ok, Map.new(files, fn {name, file} -> {name, file.text} end)}
  end

  @doc """
  Brings a browser's files and the server's together, as the module's
  documentation says.

  `files` is a map of names to what the browser has, with string keys as
  it comes from JSON: `"text"` (`nil` for a file it has deleted), `"base"`
  (the version it last agreed on, or `nil`) and `"sent"` (the versions it
  has sent since without hearing back, which are its own too). `known` is
  the `"store"` and `"saves"` of the last answer it had.

  Returns `{:ok, answer}` with the store's ID and count, `files` with the
  `rev` of each file there is now and its `text` where the browser has
  another (a file the browser is to delete has neither), and `refused`,
  the reasons for the files that were left as they were on both sides.
  `{:error, reason}` means that the browser is to change nothing.

  `allowed` is asked before anything is read and again just before each
  change is made. Unless it returns `:ok`, nothing more is done and what
  it returned comes back.
  """
  def exchange(files, known, allowed \\ fn -> :ok end)

  def exchange(files, known, allowed) when is_map(files) and is_map(known) do
    if Enum.all?(files, fn {_name, file} -> is_map(file) end) do
      locked(fn dir ->
        with :ok <- allowed.(),
             {:ok, here} <- load(dir),
             {:ok, store} <- store(dir, allowed) do
          known? = known["store"] == store.id and count(known["saves"]) <= store.saves
          state = %{dir: dir, allowed: allowed, store: store, here: here, saved?: false}

          (Map.keys(here) ++ Map.keys(files))
          |> Enum.uniq()
          # Deletions first, so that a file that was renamed has room.
          |> Enum.sort_by(&{is_binary(files[&1]["text"]), &1})
          |> Enum.reduce_while({state, %{}, %{}}, &step(&1, files[&1], known?, &2))
          |> answer()
        end
      end)
    else
      {:error, :invalid}
    end
  end

  def exchange(_files, _known, _allowed), do: {:error, :invalid}

  # An unknown count is no count this store ever gave.
  defp count(saves) when is_integer(saves), do: saves
  defp count(_saves), do: :unknown

  defp answer({:halt, error}), do: error

  defp answer({state, files, refused}) do
    {:ok, %{store: state.store.id, saves: state.store.saves, files: files, refused: refused}}
  end

  defp step(name, sent, known?, {state, files, refused}) do
    text = sent["text"]

    result =
      if name?(name) and text?(text),
        do: settle(choose(sent, state.here[name], known?), name, text, state),
        else: {:refused, :invalid}

    case result do
      {:ok, state, nil} -> {:cont, {state, files, refused}}
      {:ok, state, file} -> {:cont, {state, Map.put(files, name, file), refused}}
      {:refused, reason} -> {:cont, {state, files, Map.put(refused, name, reason)}}
      error -> {:halt, {:halt, error}}
    end
  end

  # What becomes of one file. `sent` is nil for a file the browser did
  # not name, and `here` for one the server does not have.
  defp choose(sent, here, known?) do
    text = sent["text"]
    rev = (here && here.rev) || @gone
    base = sent["base"]

    cond do
      text == (here && here.text) -> :same
      # It comes from the version that is here.
      base == rev or rev in List.wrap(sent["sent"]) -> :save
      text == nil -> :take
      # Neither this browser nor this store has met the file before.
      here == nil and not (known? and is_binary(base)) -> :save
      here != nil and known? and rev(text) == base -> :take
      true -> :lose
    end
  end

  defp settle(:same, _name, nil, state), do: {:ok, state, nil}
  defp settle(:same, name, _text, state), do: {:ok, state, %{rev: state.here[name].rev}}
  defp settle(:take, name, _text, state), do: {:ok, state, there(state.here[name])}

  defp settle(:lose, name, text, state) do
    with :ok <- keep(state, name, text), do: {:ok, state, there(state.here[name])}
  end

  defp settle(:save, name, nil, state) do
    with :ok <- keep(state, name, state.here[name].text),
         {:ok, state} <- count_save(state),
         :ok <- state.allowed.(),
         :ok <- remove(Path.join(state.dir, name)) do
      {:ok, %{state | here: Map.delete(state.here, name)}, nil}
    end
  end

  defp settle(:save, name, text, state) do
    path = Path.join(state.dir, name)

    with :ok <- room(state.here, name, text),
         {:ok, state} <- count_save(state),
         {:ok, _} <- own_dir(Path.dirname(path)),
         :ok <- PrivateFile.write(path, text, before_rename: state.allowed) do
      file = %{text: text, rev: rev(text)}
      {:ok, %{state | here: Map.put(state.here, name, file)}, %{rev: file.rev}}
    end
  end

  defp there(nil), do: %{rev: nil, text: nil}
  defp there(file), do: file

  defp text?(nil), do: true

  defp text?(text),
    do: is_binary(text) and byte_size(text) <= @max_bytes and String.valid?(text)

  defp room(here, name, text) do
    after_it = Map.put(here, name, %{text: text})

    cond do
      Enum.count(Map.keys(after_it), &snippet?/1) > @max_snippets -> {:refused, :too_many}
      total(after_it) > @max_total -> {:refused, :too_much}
      true -> :ok
    end
  end

  defp snippet?(name), do: String.starts_with?(name, "snippets/")
  defp total(files), do: Enum.sum_by(files, fn {_name, file} -> byte_size(file.text) end)

  # Keeps a whole file aside. The same text of the same file is kept once.
  defp keep(state, name, text) do
    folder = Path.join(state.dir, "kept")
    file = String.replace(name, "/", "-") <> "." <> String.slice(rev(text), 0, 12)

    with {:ok, _} <- own_dir(folder),
         {:ok, names} <- File.ls(folder),
         :ok <- kept_room(folder, names, file, text) do
      PrivateFile.write(Path.join(folder, file), text, before_rename: state.allowed)
    end
  end

  defp kept_room(folder, names, file, text) do
    cond do
      file in names ->
        :ok

      length(names) >= @max_kept ->
        {:refused, :kept_full}

      true ->
        sizes = for name <- names, do: size(Path.join(folder, name))

        if Enum.sum(sizes) + byte_size(text) > @max_kept_total,
          do: {:refused, :kept_full},
          else: :ok
    end
  end

  defp size(path) do
    case File.lstat(path) do
      {:ok, stat} -> stat.size
      _ -> 0
    end
  end

  defp remove(path) do
    with {:error, :enoent} <- File.rm(path), do: :ok
  end

  ## The store's ID and count

  defp store(dir, allowed) do
    with {:ok, text} <- read(dir, "store.json") do
      case text && Jason.decode(text) do
        {:ok, %{"id" => id, "saves" => saves}} when is_binary(id) and is_integer(saves) ->
          {:ok, %{id: id, saves: saves}}

        # New, or damaged: no browser knows this one.
        _ ->
          write_store(dir, %{id: Ecto.UUID.generate(), saves: 0}, allowed)
      end
    end
  end

  # Once for each exchange, and before its first change, so that a count
  # is never behind the files.
  defp count_save(%{saved?: true} = state), do: {:ok, state}

  defp count_save(%{store: store} = state) do
    with {:ok, store} <- write_store(state.dir, %{store | saves: store.saves + 1}, state.allowed),
         do: {:ok, %{state | store: store, saved?: true}}
  end

  defp write_store(dir, store, allowed) do
    with :ok <-
           PrivateFile.write(Path.join(dir, "store.json"), Jason.encode!(store),
             before_rename: allowed
           ),
         do: {:ok, store}
  end

  ## Reading

  # Every file there is. One that cannot be read is an error, because a
  # browser must not take a file that is there for one that is not. So is
  # a folder with more in it than is ever saved here.
  defp load(dir) do
    with {:ok, snippets} <- snippets(dir) do
      Enum.reduce_while(@files ++ snippets, {:ok, %{}}, fn name, {:ok, files} ->
        with {:ok, text} when is_binary(text) <- read(dir, name),
             files = Map.put(files, name, %{text: text, rev: rev(text)}),
             true <- total(files) <= @max_total do
          {:cont, {:ok, files}}
        else
          {:ok, nil} -> {:cont, {:ok, files}}
          false -> {:halt, {:error, {:store, :too_much}}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp snippets(dir) do
    folder = Path.join(dir, "snippets")

    with {:ok, _} <- File.lstat(folder),
         {:ok, _} <- own_dir(folder),
         {:ok, names} <- File.ls(folder) do
      names = names |> Enum.map(&("snippets/" <> &1)) |> Enum.filter(&name?/1)

      if length(names) <= @max_snippets,
        do: {:ok, names},
        else: {:error, {:store, :too_many}}
    else
      {:error, :enoent} -> {:ok, []}
      error -> error
    end
  end

  # Only a plain file is read, so a link put here does not hand a browser
  # another file.
  defp read(dir, name) do
    path = Path.join(dir, name)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <-
           File.lstat(path),
         {:ok, text} <- File.read(path),
         true <- text?(text) do
      {:ok, text}
    else
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unreadable}
    end
  end

  defp rev(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp locked(fun) do
    case dir() do
      nil ->
        {:error, :disabled}

      dir ->
        work = fn -> with {:ok, dir} <- own_dir(dir), do: fun.(dir) end
        id = {{__MODULE__, dir}, self()}

        with :aborted <- :global.trans(id, work, [node()], @lock_tries), do: {:error, :busy}
    end
  end

  # The reason is a sentence with the folder's path in it.
  defp own_dir(path) do
    with {:error, why} <- Paths.own_dir(path), do: {:error, {:folder, why}}
  end
end
