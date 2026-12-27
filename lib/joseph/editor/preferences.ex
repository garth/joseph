defmodule Joseph.Editor.Preferences do
  @moduledoc """
  The user's preferences in the editor, kept on the server so that every
  browser has the same ones.

  The editor's page keeps them in the browser: another browser, or
  another device, starts with none. So a script on that page
  (`assets/js/editor_page.js`) copies them here and back, through
  `JosephWeb.EditorProxy.Preferences`. The files are those of VS Code's
  user folder, under the names it gives them: `settings.json`,
  `keybindings.json`, `tasks.json` and `snippets/<file>`. Nothing else
  is taken. Which folders are trusted, above all, stays in each browser.

  They are in the folder `config :joseph, :editor, preferences_dir:`
  names (`JOSEPH_EDITOR_PREFERENCES_DIR`; the NixOS module puts it in the
  editor's data folder). Without it nothing is kept here and each browser
  has its own, as the editor does by itself.

  Settings can hold a token, so the folder is for its owner alone and no
  text of a file is ever logged. A write names the version it replaces,
  so that two browsers cannot overwrite each other unseen. When a browser
  finds that it and the server both have a file and they do not agree,
  it gives its own copy to `keep/2` before it changes anything, and that
  goes in the folder `kept`.
  """

  alias Joseph.PrivateFile

  @files ~w(settings.json keybindings.json tasks.json)
  @snippet ~r/\Asnippets\/[^.\/\\\x00-\x1f\x7f][^\/\\\x00-\x1f\x7f]{0,99}\z/u
  @max_bytes 1_000_000
  @max_snippets 200
  @max_kept 100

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

  @doc "Whether `name` is a file that is kept: one of VS Code's three, or a snippet file."
  def name?(name) when name in @files, do: true

  def name?(name) when is_binary(name) do
    String.valid?(name) and name =~ @snippet and
      String.ends_with?(name, [".json", ".code-snippets"])
  end

  def name?(_name), do: false

  @doc """
  Every file there is, as `{:ok, %{name => %{text: text, rev: rev}}}`, or
  `{:error, reason}` when one cannot be read: a browser must not take a
  file that is there for one that is not.
  """
  def all do
    dir = dir()

    with {:ok, snippets} <- snippets(dir) do
      Enum.reduce_while(@files ++ snippets, {:ok, %{}}, fn name, {:ok, files} ->
        case read(dir, name) do
          {:ok, nil} -> {:cont, {:ok, files}}
          {:ok, text} -> {:cont, {:ok, Map.put(files, name, %{text: text, rev: rev(text)})}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  @doc """
  Puts `text` in the file `name`, or removes the file for `nil`, when the
  version there is `base`: a `rev`, or `nil` for no file. Returns
  `{:ok, rev}`, or `{:error, reason}`: `:conflict` when another version is
  there, `:invalid` for a name or a text that is not taken, `:too_many`
  for one snippet file too many, or a file error.
  """
  def put(name, text, base) do
    if name?(name) and text?(text),
      do: locked(fn dir -> replace(dir, name, text, base) end),
      else: {:error, :invalid}
  end

  @doc """
  Keeps a browser's own copy of a file aside, in the folder `kept`. The
  same text is kept once, and the oldest go when there are more than
  #{@max_kept}.
  """
  def keep(name, text) do
    if name?(name) and is_binary(text) and text?(text) do
      locked(fn dir ->
        kept = Path.join(dir, "kept")
        file = String.replace(name, "/", "-") <> "." <> String.slice(rev(text), 0, 12)

        with :ok <- folder(kept),
             :ok <- PrivateFile.write(Path.join(kept, file), text) do
          prune(kept)
        end
      end)
    else
      {:error, :invalid}
    end
  end

  defp text?(nil), do: true

  defp text?(text),
    do: is_binary(text) and byte_size(text) <= @max_bytes and String.valid?(text)

  defp replace(dir, name, text, base) do
    path = Path.join(dir, name)

    with {:ok, now} <- read(dir, name),
         :ok <- if(rev(now) == base, do: :ok, else: {:error, :conflict}),
         :ok <- room(dir, name, now, text),
         :ok <- folder(Path.dirname(path)),
         :ok <- write(path, text) do
      {:ok, rev(text)}
    end
  end

  defp write(path, nil) do
    with {:error, :enoent} <- File.rm(path), do: :ok
  end

  defp write(path, text), do: PrivateFile.write(path, text)

  defp room(dir, "snippets/" <> _, nil, text) when is_binary(text) do
    with {:ok, names} <- snippets(dir),
         do: if(length(names) < @max_snippets, do: :ok, else: {:error, :too_many})
  end

  defp room(_dir, _name, _now, _text), do: :ok

  defp snippets(dir) do
    case File.ls(Path.join(dir, "snippets")) do
      {:ok, names} -> {:ok, names |> Enum.map(&("snippets/" <> &1)) |> Enum.filter(&name?/1)}
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only a plain file is read, so a link put here does not hand a browser
  # another file.
  defp read(dir, name) do
    path = Path.join(dir, name)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <-
           File.lstat(path),
         {:ok, text} <- File.read(path),
         true <- String.valid?(text) do
      {:ok, text}
    else
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unreadable}
    end
  end

  defp rev(nil), do: nil
  defp rev(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp locked(fun) do
    case dir() do
      nil ->
        {:error, :disabled}

      dir ->
        :global.trans({{__MODULE__, dir}, self()}, fn ->
          with :ok <- folder(dir), do: fun.(dir)
        end)
    end
  end

  defp folder(path) do
    if File.dir?(path) do
      :ok
    else
      with :ok <- File.mkdir_p(path), do: File.chmod(path, 0o700)
    end
  end

  defp prune(kept) do
    with {:ok, names} <- File.ls(kept) do
      names
      |> Enum.map(&Path.join(kept, &1))
      |> Enum.sort_by(&mtime/1, :desc)
      |> Enum.drop(@max_kept)
      |> Enum.each(&File.rm/1)
    end
  end

  defp mtime(path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      _ -> 0
    end
  end
end
