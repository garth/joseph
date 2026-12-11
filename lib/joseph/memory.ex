defmodule Joseph.Memory do
  @moduledoc """
  Joseph's memory: what it has learnt about the user and their projects,
  kept as Markdown files in the vault so that it lasts across
  conversations and does not depend on the harness Joseph runs in.

  It follows Claude Code's auto memory. Each memory is one file holding
  one fact, with front matter:

      ---
      name: british-english
      description: Garth wants everything written in British English
      type: feedback
      source: user
      created: 2026-12-11T09:30:00Z
      modified: 2026-12-11T09:30:00Z
      ---

      Write in British English.

      **Why:** ...
      **How to apply:** ...

  `type` is one of `user`, `feedback`, `project` and `reference`, and
  `source` one of `user` (the user said it), `inferred` (Joseph worked it
  out), `task` (a task suggested it) and `imported`. The server sets
  `modified`, and `created` when it is missing. `MEMORY.md`, the index,
  has one line for each memory and goes into the instructions at launch;
  its first 200 lines or 25 KB, whichever is less.

  There are two kinds of scope:

    * `:joseph`, Joseph's own memory, in the vault's `coordinator/`
      folder;
    * `{:repo, name}`, what Joseph has learnt about a configured
      repository, in `repos/<name>/`. Its index goes into the
      instructions of every task on that repository, which can read it
      but not write it.

  Every write goes through `Joseph.Vault`, so it is atomic and one at a
  time for each folder. Each change is broadcast on the `"memory"` topic
  as `{:memory_changed, scope}`.
  """

  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.Vault

  @index "MEMORY.md"
  @types ~w(user feedback project reference)
  @sources ~w(user inferred task imported)
  @max_file_bytes 16_384
  @max_index_bytes 65_536
  @max_files 500
  @prompt_lines 200
  @prompt_bytes 25_600
  @topic "memory"
  @preference "memory"

  @type scope :: :joseph | {:repo, String.t()}

  def index_name, do: @index
  def types, do: @types
  def sources, do: @sources
  def topic, do: @topic
  def max_file_bytes, do: @max_file_bytes

  # The switch -------------------------------------------------------------

  @doc "Whether memory is on. It is unless the user turned it off in Settings."
  def enabled? do
    case Repo.get(Preference, @preference) do
      %Preference{value: "off"} -> false
      _ -> true
    end
  end

  @doc "Turns memory on or off."
  def put_enabled(on?) when is_boolean(on?) do
    if on? do
      with %Preference{} = pref <- Repo.get(Preference, @preference), do: Repo.delete!(pref)
    else
      Repo.insert!(%Preference{key: @preference, value: "off"},
        on_conflict: {:replace, [:value, :updated_at]},
        conflict_target: :key
      )
    end

    broadcast(:switch)
    :ok
  end

  # Scopes -----------------------------------------------------------------

  @doc """
  The scope a session's memory comes from: the repository of a `repo`
  workspace, or `nil`.
  """
  def scope_for(%{workspace_id: id}) when is_binary(id) do
    case Joseph.Workspaces.get(id) do
      %{type: "repo", repo: repo} when is_binary(repo) -> {:repo, repo}
      _ -> nil
    end
  end

  def scope_for(_session), do: nil

  @doc """
  Every scope there is: Joseph's own, then each configured repository and
  each repository folder already in the vault, by name.
  """
  def scopes do
    configured = Enum.map(Joseph.Workspaces.repos(), & &1.name)

    stored =
      case File.ls(Vault.location(:repos)) do
        {:ok, names} -> Enum.filter(names, &(repo_name?(&1) and File.dir?(dir({:repo, &1}))))
        _ -> []
      end

    [:joseph | (configured ++ stored) |> Enum.uniq() |> Enum.sort() |> Enum.map(&{:repo, &1})]
  end

  @doc "A label for a scope, for people."
  def label(:joseph), do: "Joseph"
  def label({:repo, name}), do: name

  @doc "The scope a label from `key/1` names, or `nil`."
  def from_key("joseph"), do: :joseph

  def from_key("repo:" <> name) do
    if repo_name?(name), do: {:repo, name}
  end

  def from_key(_key), do: nil

  @doc "A short string for a scope, as `from_key/1` reads it."
  def key(:joseph), do: "joseph"
  def key({:repo, name}), do: "repo:" <> name

  @doc "Where a scope's files are, whether or not the folder exists."
  def dir(:joseph), do: Vault.location(:coordinator)
  def dir({:repo, name}), do: Path.join(Vault.location(:repos), name)

  defp vault(:joseph, file), do: {:coordinator, file}
  defp vault({:repo, name}, file), do: {:repos, name <> "/" <> file}

  # Reading ----------------------------------------------------------------

  @doc """
  The memories in a scope, by file name, not counting the index. Each is
  a map with `:file`, `:name`, `:description`, `:type`, `:source`,
  `:modified`, `:bytes`, `:indexed` (whether the index names the file)
  and `:problem`, which is `nil` when its front matter is good.
  """
  def list(scope) do
    index = index(scope)

    scope
    |> files()
    |> Enum.map(fn file ->
      content = read!(scope, file)
      meta = meta(content)

      %{
        file: file,
        name: meta["name"],
        description: meta["description"],
        type: meta["type"],
        source: meta["source"],
        modified: meta["modified"],
        bytes: byte_size(content),
        indexed: String.contains?(index, "(" <> file <> ")"),
        problem: problem(content)
      }
    end)
  end

  @doc "The file names in a scope, the index left out, sorted."
  def files(scope) do
    case File.ls(dir(scope)) do
      {:ok, names} ->
        names
        |> Enum.filter(&(file_name?(&1) and &1 != @index))
        |> Enum.filter(&regular?(scope, &1))
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc "Whether a scope has a file called `file`."
  def exists?(scope, file), do: file_name?(file) and regular?(scope, file)

  defp regular?(scope, file) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(dir(scope), file)))
  end

  @doc "A file of a scope: `{:ok, content}` or `{:error, reason}`."
  def read(scope, file) do
    with :ok <- check_name(file),
         {folder, relative} = vault(scope, file),
         {:ok, path} <- Vault.resolve(folder, relative) do
      case File.read(path) do
        {:ok, content} -> {:ok, content}
        {:error, :enoent} -> {:error, {:no_such_file, file}}
        {:error, :eisdir} -> {:error, {:no_such_file, file}}
        {:error, reason} -> {:error, {:file, path, reason}}
      end
    end
  end

  defp read!(scope, file) do
    case read(scope, file) do
      {:ok, content} -> content
      _ -> ""
    end
  end

  @doc "A scope's index, or an empty string when it has none."
  def index(scope), do: read!(scope, @index)

  @doc """
  A scope's index as it goes into instructions: its first #{@prompt_lines}
  lines or #{@prompt_bytes} bytes, whichever is less, with a line saying
  so when it was cut. An empty string when there is no index.
  """
  def index_for_prompt(scope) do
    index = String.trim(index(scope))
    lines = String.split(index, "\n")
    kept = Enum.take(lines, @prompt_lines) |> Enum.join("\n")

    kept =
      if byte_size(kept) > @prompt_bytes do
        kept |> binary_part(0, @prompt_bytes) |> String.replace(~r/[^\n]*\z/, "") |> valid()
      else
        kept
      end

    if kept != index,
      do:
        kept <>
          "\n\n(The index is longer than this and was cut here. View the folder for the " <>
          "rest, and make the index shorter.)",
      else: kept
  end

  # Cutting at a byte can split a character; drop what is left of it.
  defp valid(text) do
    if String.valid?(text), do: text, else: String.replace_invalid(text, "")
  end

  @doc "The front matter of a memory file as a map, or an empty map."
  def meta(content) do
    with {:ok, yaml, _body} <- split(content),
         {:ok, %{} = data} <- YamlElixir.read_from_string(yaml) do
      data
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  # Writing ----------------------------------------------------------------

  @doc """
  Writes a file in a scope, whole, after the checks: a good file name, the
  size limits, no secret, and for a memory, front matter with `name`,
  `description`, a `type` and a `source`. The server sets `modified`, and
  `created` when it is missing. Returns `{:ok, content}` with what was
  written.
  """
  def write(scope, file, content) when is_binary(content) do
    with :ok <- check_name(file),
         :ok <- check_scope(scope),
         :ok <- check_count(scope, file),
         content = if(file == @index, do: content, else: stamp(content)),
         :ok <- check_content(file, content) do
      {folder, relative} = vault(scope, file)

      case Vault.write(folder, relative, content) do
        {:ok, _path} ->
          broadcast(scope)
          {:ok, content}

        error ->
          error
      end
    end
  end

  @doc """
  Deletes a file in a scope. With `unindex: true` the lines of the index
  that link to it go too.
  """
  def delete(scope, file, opts \\ []) do
    with :ok <- check_name(file),
         {folder, relative} = vault(scope, file),
         {:ok, path} <- Vault.resolve(folder, relative),
         true <- regular?(scope, file) || {:error, {:no_such_file, file}} do
      result =
        Vault.locked(folder, fn ->
          case File.rm(path) do
            :ok -> :ok
            {:error, reason} -> {:error, {:file, path, reason}}
          end
        end)

      with :ok <- result do
        if opts[:unindex] && file != @index, do: unindex(scope, file)
        broadcast(scope)
        :ok
      end
    end
  end

  @doc """
  Renames or moves a file, within a scope or to another. The target must
  not exist.
  """
  def rename(from_scope, from, to_scope, to) do
    with :ok <- check_name(from),
         :ok <- check_name(to),
         :ok <- check_scope(to_scope),
         {:ok, content} <- read(from_scope, from),
         :ok <- if(exists?(to_scope, to), do: {:error, {:exists, to}}, else: :ok),
         {:ok, _} <- write(to_scope, to, content) do
      delete(from_scope, from)
    end
  end

  defp unindex(scope, file) do
    index = index(scope)
    kept = index |> String.split("\n") |> Enum.reject(&String.contains?(&1, "(" <> file <> ")"))

    if length(kept) != length(String.split(index, "\n")) do
      write(scope, @index, Enum.join(kept, "\n"))
    end
  end

  # Adds the server's timestamps to a memory's front matter: `modified`
  # always, `created` when it has none. A file with no front matter is
  # left alone, and the check refuses it.
  defp stamp(content) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case Regex.run(~r/\A(---[ \t]*\r?\n)(.*?)(\r?\n---[ \t]*(?:\r?\n|\z))(.*)\z/s, content) do
      [_, open, yaml, close, body] ->
        lines = String.split(yaml, "\n")
        lines = put_line(lines, "modified", now, true)
        lines = put_line(lines, "created", now, false)
        open <> Enum.join(lines, "\n") <> close <> body

      nil ->
        content
    end
  end

  # Sets a top-level key of the front matter, or leaves it when it is
  # there and `replace` is false.
  defp put_line(lines, key, value, replace) do
    prefix = key <> ":"

    if Enum.any?(lines, &String.starts_with?(&1, prefix)) do
      if replace,
        do:
          Enum.map(lines, fn line ->
            if String.starts_with?(line, prefix), do: "#{key}: #{value}", else: line
          end),
        else: lines
    else
      lines ++ ["#{key}: #{value}"]
    end
  end

  # Checks -----------------------------------------------------------------

  @doc """
  What is wrong with a memory file's content, in words, or `nil`.
  """
  def problem(content) do
    case split(content) do
      {:ok, "", _} ->
        "it has no front matter: it must begin with a --- line, the fields, and another ---"

      {:ok, _yaml, _body} ->
        meta = meta(content)

        cond do
          meta == %{} ->
            "its front matter is not a YAML mapping"

          not text?(meta["name"]) ->
            "its front matter has no name"

          not text?(meta["description"]) ->
            "its front matter has no description"

          meta["type"] not in @types ->
            "its type must be one of " <> Enum.join(@types, ", ")

          meta["source"] not in @sources ->
            "its source must be one of " <> Enum.join(@sources, ", ")

          true ->
            nil
        end
    end
  end

  defp text?(value), do: is_binary(value) and String.trim(value) != ""

  defp check_content(file, content) do
    limit = if file == @index, do: @max_index_bytes, else: @max_file_bytes

    cond do
      not String.valid?(content) ->
        {:error, :not_text}

      byte_size(content) > limit ->
        {:error, {:too_large, file, limit}}

      Joseph.Transcript.redact(content) != content ->
        {:error, :secret}

      file != @index and problem(content) ->
        {:error, {:invalid_memory, file, problem(content)}}

      true ->
        :ok
    end
  end

  defp check_count(scope, file) do
    if exists?(scope, file) or file == @index or length(files(scope)) < @max_files,
      do: :ok,
      else: {:error, {:too_many, @max_files}}
  end

  # A repository's memory can only be made for a configured repository;
  # one already in the vault can still be changed.
  defp check_scope(:joseph), do: :ok

  defp check_scope({:repo, name}) do
    cond do
      not repo_name?(name) -> {:error, {:unknown_repo, name}}
      Joseph.Workspaces.repo_path(name) -> :ok
      File.dir?(dir({:repo, name})) -> :ok
      true -> {:error, {:unknown_repo, name}}
    end
  end

  defp check_name(file) do
    if file_name?(file), do: :ok, else: {:error, {:invalid_name, file}}
  end

  @doc """
  Whether `file` may name a memory file: letters, digits, `.`, `_` and
  `-`, beginning with a letter or digit and ending in `.md`, at most 100
  characters.
  """
  def file_name?(file) when is_binary(file) do
    byte_size(file) <= 100 and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\.md\z/, file)
  end

  def file_name?(_file), do: false

  @doc "Whether `name` may name a repository's memory folder."
  def repo_name?(name) when is_binary(name),
    do: byte_size(name) <= 100 and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, name)

  def repo_name?(_name), do: false

  defp split(content) do
    case Regex.run(~r/\A---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n(.*))?\z/s, content) do
      [_, yaml] -> {:ok, yaml, ""}
      [_, yaml, body] -> {:ok, yaml, body}
      nil -> {:ok, "", content}
    end
  end

  # Import -----------------------------------------------------------------

  @doc """
  The Claude Code memory folders on this machine that hold memories:
  `projects/*/memory` in Claude Code's configuration folder
  (`CLAUDE_CONFIG_DIR`, or `~/.claude`). Each is a map with `:path`,
  `:project` (the folder's name, which is the project's path with `-` for
  `/`) and `:count`.
  """
  def claude_code_folders do
    root = Path.join(claude_dir(), "projects")

    case File.ls(root) do
      {:ok, projects} ->
        for project <- Enum.sort(projects),
            path = Path.join([root, project, "memory"]),
            File.dir?(path),
            count = length(importable(path)),
            count > 0,
            do: %{path: path, project: project, count: count}

      _ ->
        []
    end
  end

  defp claude_dir do
    Application.get_env(:joseph, :claude_config_dir) ||
      System.get_env("CLAUDE_CONFIG_DIR") ||
      Path.expand("~/.claude")
  end

  defp importable(path) do
    case File.ls(path) do
      {:ok, names} ->
        names
        |> Enum.filter(&(file_name?(&1) and &1 != @index))
        |> Enum.filter(
          &match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(path, &1)))
        )
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc """
  Copies the memories in a Claude Code memory folder into a scope, once.

  Each file keeps its name, description and body. Its type comes from
  `metadata.type` (or `type`), its `source` becomes `imported`, with the
  folder in `imported_from`, and it is dated now. A file whose name the
  scope already has, or that cannot be read as a memory or holds what
  looks like a secret, is skipped. Each imported file gets a line in the
  scope's index: its line from the folder's own `MEMORY.md` when it has
  one, otherwise one made from its name and description.

  Returns `{:ok, %{imported: files, skipped: [{file, reason}]}}`.
  """
  def import_folder(source, scope) when is_binary(source) do
    with :ok <- check_scope(scope),
         true <- File.dir?(source) || {:error, {:no_such_folder, source}} do
      source_index =
        case File.read(Path.join(source, @index)) do
          {:ok, text} -> text
          _ -> ""
        end

      results =
        for file <- importable(source) do
          {file, import_file(source, file, scope)}
        end

      imported = for {file, :ok} <- results, do: file
      skipped = for {file, {:skip, why}} <- results, do: {file, why}

      if imported != [] do
        lines = Enum.map(imported, &index_line(scope, source_index, &1))
        current = index(scope) |> String.trim_trailing()
        heading = if current == "", do: "", else: current <> "\n"
        write(scope, @index, heading <> Enum.join(lines, "\n") <> "\n")
      end

      {:ok, %{imported: imported, skipped: skipped}}
    end
  end

  defp import_file(source, file, scope) do
    with :ok <-
           if(exists?(scope, file),
             do: {:skip, "a memory of that name is already there"},
             else: :ok
           ),
         {:ok, content} <- File.read(Path.join(source, file)) |> skip_on_error(),
         {:ok, converted} <- convert(content, source) do
      case write(scope, file, converted) do
        {:ok, _} -> :ok
        {:error, :secret} -> {:skip, "it looks like it holds a secret"}
        {:error, reason} -> {:skip, inspect(reason)}
      end
    end
  end

  defp skip_on_error({:ok, content}), do: {:ok, content}
  defp skip_on_error({:error, reason}), do: {:skip, "it cannot be read: #{inspect(reason)}"}

  defp convert(content, source) do
    meta = meta(content)
    type = get_in(meta, ["metadata", "type"]) || meta["type"]

    {_, _, body} =
      case split(content) do
        {:ok, yaml, body} -> {:ok, yaml, body}
      end

    cond do
      not text?(meta["name"]) or not text?(meta["description"]) ->
        {:skip, "it has no name or description"}

      type not in @types ->
        {:skip, "its type is not one of " <> Enum.join(@types, ", ")}

      true ->
        {:ok,
         """
         ---
         name: #{yaml_string(meta["name"])}
         description: #{yaml_string(meta["description"])}
         type: #{type}
         source: imported
         imported_from: #{yaml_string(source)}
         ---
         """ <> String.trim_leading(body, "\n")}
    end
  end

  # A string as a YAML scalar on one line, quoted when it needs to be.
  defp yaml_string(value) do
    value = value |> to_string() |> String.replace(~r/\s*\n\s*/, " ")

    if Regex.match?(~r/\A[A-Za-z0-9][^:#"'\n]*\z/, value) and not String.ends_with?(value, " "),
      do: value,
      else: Jason.encode!(value)
  end

  defp index_line(scope, source_index, file) do
    found =
      source_index
      |> String.split("\n")
      |> Enum.find(&String.contains?(&1, "(" <> file <> ")"))

    found ||
      (
        meta = meta(read!(scope, file))
        "- [#{meta["name"]}](#{file}) — #{meta["description"]}"
      )
  end

  defp broadcast(scope),
    do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:memory_changed, scope})
end
