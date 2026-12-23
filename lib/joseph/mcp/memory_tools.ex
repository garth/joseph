defmodule Joseph.MCP.MemoryTools do
  @moduledoc """
  The `memory` tool, over `Joseph.Memory`. `Joseph.MCP.Tools` lists it
  with the others and passes its calls here.

  Its commands are those of the Claude API's memory tool (`view`,
  `create`, `str_replace`, `insert`, `delete`, `rename`), on paths under
  `/memories`, so that a model meets an interface it knows. Joseph's
  tool sees its own memory at `/memories` and each repository's at
  `/memories/repos/<name>`, and may use every command. A worker on a
  repository has a tool of the same name with `view` alone, and sees
  that repository's memory at `/memories`. Nobody else has it, and
  nobody has it while memory is off.

  A path is taken apart into a scope and a file name, which
  `Joseph.Memory` checks again, so no path can leave the memory folders:
  there are no subfolders, and a file name is letters, digits, `.`, `_`
  and `-` ending in `.md`.
  """

  alias Joseph.Memory
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @root "/memories"

  @commands ~w(view create str_replace insert delete rename)

  @path %{
    type: "string",
    description: "A path under /memories, such as /memories/MEMORY.md."
  }

  @definitions [
    %{
      name: "memory",
      roles: [:coordinator],
      description:
        "Your memory, which lasts across conversations and whichever harness runs you. " <>
          "It works like the Claude API's memory tool: files under /memories. " <>
          "/memories holds your own memories, one fact to a file, and the index " <>
          "/memories/MEMORY.md, which you keep up to date. /memories/repos/<name> holds " <>
          "what you have learnt about the repository called name, with its own " <>
          "MEMORY.md; every task on that repository is given that index and can read " <>
          "the files. There are no other folders. A file name is letters, digits, ., _ " <>
          "and -, beginning with a letter or a digit and ending in .md. Commands: view " <>
          "(a folder lists its files with each " <>
          "one's type and description; a file shows its lines, numbered, optionally " <>
          "only view_range [first, last], with -1 for the end), create (writes " <>
          "file_text as the whole file, new or replaced), str_replace (old_str must " <>
          "occur exactly once; new_str takes its place), insert (insert_text after line " <>
          "insert_line, 0 for the top), delete, and rename (old_path to new_path, which " <>
          "must not exist; it can move a memory between your memory and a " <>
          "repository's). A memory file must begin with front matter holding name, " <>
          "description, type (user, feedback, project or reference) and source (user, " <>
          "inferred, task or imported); the server adds created and modified. A write " <>
          "that looks like it holds a password, token or key is refused.",
      inputSchema: %{
        type: "object",
        properties: %{
          command: %{type: "string", enum: @commands},
          path: @path,
          view_range: %{
            type: "array",
            items: %{type: "integer"},
            description: "For view of a file: the first and last line, -1 for the end."
          },
          file_text: %{type: "string", description: "For create: the whole file."},
          old_str: %{type: "string", description: "For str_replace: the text to replace."},
          new_str: %{type: "string", description: "For str_replace: its replacement."},
          insert_line: %{
            type: "integer",
            description: "For insert: the line to insert after, 0 for the top."
          },
          insert_text: %{type: "string", description: "For insert: the text."},
          old_path: %{type: "string", description: "For rename: the file now."},
          new_path: %{type: "string", description: "For rename: its new path."}
        },
        required: ["command"]
      }
    },
    %{
      name: "memory",
      roles: [:worker],
      description:
        "Read what Joseph has learnt about the repository you are working on, from " <>
          "earlier tasks and from the user. It is files under /memories: the index " <>
          "/memories/MEMORY.md, which you were given at the start, and one file for " <>
          "each memory. The only command is view: of /memories, it lists the files " <>
          "with each one's type and description; of a file, it shows its lines, " <>
          "numbered, optionally only view_range [first, last], with -1 for the end. " <>
          "You cannot change this memory. To suggest an entry, use memory_suggestions " <>
          "in complete_task.",
      inputSchema: %{
        type: "object",
        properties: %{
          command: %{type: "string", enum: ["view"]},
          path: @path,
          view_range: %{
            type: "array",
            items: %{type: "integer"},
            description: "The first and last line, -1 for the end."
          }
        },
        required: ["command", "path"]
      }
    }
  ]

  def definitions, do: @definitions
  def names, do: ["memory"]

  @doc """
  Whether `caller` has the memory tool now: memory is on, and the caller
  is Joseph or a worker on a repository.
  """
  def available?(%Session{} = caller, role) do
    Memory.enabled?() and
      case role do
        :coordinator -> true
        :worker -> Memory.scope_for(caller) != nil
        _ -> false
      end
  end

  @doc "Runs the memory tool for `caller`. Returns `{:ok, text}` or `{:error, message}`."
  def run(%Session{} = caller, role, args) do
    result =
      case {role, args["command"]} do
        {_, "view"} -> view(caller, role, args)
        {:coordinator, command} when command in @commands -> changed(caller, command, args)
        {:worker, _} -> {:error, "the only command you have is view"}
        {_, command} -> {:error, "unknown command #{inspect(command)}"}
      end

    case result do
      {:ok, text} -> {:ok, text}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # Paths ------------------------------------------------------------------

  # What a path names, for Joseph: `{:dir, scope}`, `:repos`, or
  # `{:file, scope, file}`. For a worker, its repository is the root.
  defp parse(path, caller, role) do
    with {:ok, segments} <- segments(path) do
      case {role, segments} do
        {:coordinator, []} -> {:ok, {:dir, :joseph}}
        {:coordinator, ["repos"]} -> {:ok, :repos}
        {:coordinator, ["repos", name]} -> repo(name, &{:dir, &1})
        {:coordinator, ["repos", name, file]} -> repo(name, &{:file, &1, file})
        {:coordinator, [file]} -> {:ok, {:file, :joseph, file}}
        {:worker, []} -> {:ok, {:dir, Memory.scope_for(caller)}}
        {:worker, [file]} -> {:ok, {:file, Memory.scope_for(caller), file}}
        _ -> {:error, {:bad_path, path}}
      end
    end
  end

  defp repo(name, fun) do
    if Memory.repo_name?(name), do: {:ok, fun.({:repo, name})}, else: {:error, {:bad_path, name}}
  end

  # The parts of a path below /memories. The prefix may be left out.
  defp segments(path) when is_binary(path) do
    trimmed = String.trim(path)

    rest =
      cond do
        trimmed in [@root, @root <> "/", "", "/"] ->
          ""

        String.starts_with?(trimmed, @root <> "/") ->
          String.replace_prefix(trimmed, @root <> "/", "")

        String.starts_with?(trimmed, "/") ->
          nil

        true ->
          trimmed
      end

    segments = if rest, do: rest |> String.trim_trailing("/") |> String.split("/", trim: false)

    cond do
      rest == nil -> {:error, {:bad_path, path}}
      rest == "" -> {:ok, []}
      Enum.any?(segments, &(&1 in ["", ".", ".."])) -> {:error, {:bad_path, path}}
      true -> {:ok, segments}
    end
  end

  defp segments(_path), do: {:error, :path_required}

  defp shown(:joseph, file), do: Path.join(@root, file)
  defp shown({:repo, name}, file), do: Path.join([@root, "repos", name, file])

  defp shown_for(:worker, _scope, file), do: Path.join(@root, file)
  defp shown_for(_role, scope, file), do: shown(scope, file)

  # View -------------------------------------------------------------------

  defp view(caller, role, args) do
    path = args["path"] || @root

    with {:ok, target} <- parse(path, caller, role) do
      case target do
        :repos -> {:ok, repos_listing()}
        {:dir, scope} -> {:ok, listing(scope, role)}
        {:file, scope, file} -> view_file(scope, file, role, args["view_range"])
      end
    end
  end

  defp repos_listing do
    case Enum.filter(Memory.scopes(), &match?({:repo, _}, &1)) do
      [] ->
        "No repository is configured, so there is no repository memory."

      repos ->
        lines =
          for scope <- repos do
            "- #{shown(scope, "")} (#{count(length(Memory.files(scope)))})"
          end

        "Repository memories:\n" <> Enum.join(lines, "\n")
    end
  end

  defp listing(scope, role) do
    memories = Memory.list(scope)
    index = Memory.index(scope)
    root = shown_for(role, scope, "")

    head =
      "#{root} (#{if scope == :joseph, do: "your memory", else: "memory for the repository " <> Memory.label(scope)}): " <>
        count(length(memories)) <>
        if(index == "", do: ", and no index yet", else: ", and the index")

    index_line =
      if index != "",
        do: ["- #{Memory.index_name()} (the index, #{byte_size(index)} bytes)"],
        else: []

    lines =
      Enum.map(memories, fn m ->
        "- #{m.file} [#{m.type || "no type"}, #{m.source || "no source"}] " <>
          "#{m.description || ""}" <>
          if(m.indexed, do: "", else: " (not in the index)") <>
          if(m.problem, do: " (problem: #{m.problem})", else: "")
      end)

    repos =
      if role == :coordinator and scope == :joseph do
        case Enum.filter(Memory.scopes(), &match?({:repo, _}, &1)) do
          [] ->
            []

          repos ->
            [
              "",
              "Repository memories: " <>
                Enum.map_join(repos, ", ", fn scope ->
                  "#{shown(scope, "")} (#{count(length(Memory.files(scope)))})"
                end)
            ]
        end
      else
        []
      end

    Enum.join([head | index_line ++ lines ++ repos], "\n")
  end

  defp count(1), do: "1 memory"
  defp count(n), do: "#{n} memories"

  # A file with a secret is refused when it is written, but one written
  # under older rules, restored or edited by hand may hold one. The whole
  # file is masked before the range is cut from it and its lines are
  # numbered: a line of a private key alone, or a name behind a number and
  # a tab, no longer looks like what it is. A secret of several lines
  # becomes one line, so the numbers are those of the masked text.
  defp view_file(scope, file, role, range) do
    with {:ok, content} <- Memory.read(scope, file) do
      lines = content |> Joseph.Secrets.masked() |> String.split("\n")
      total = length(lines)

      {first, last} =
        case range do
          [a, b] when is_integer(a) and is_integer(b) ->
            {max(a, 1), if(b == -1, do: total, else: min(b, total))}

          _ ->
            {1, total}
        end

      numbered =
        lines
        |> Enum.with_index(1)
        |> Enum.filter(fn {_line, n} -> n >= first and n <= last end)
        |> Enum.map_join("\n", fn {line, n} ->
          String.pad_leading(Integer.to_string(n), 6) <> "\t" <> line
        end)

      {:ok, "Here is #{shown_for(role, scope, file)}, with line numbers:\n" <> numbered}
    end
  end

  # Changes ----------------------------------------------------------------

  # A change is made, and recorded in Joseph's log, in its session's own
  # process and only while the conversation is open, so a reset cannot
  # come between the two: a call let in just before a reset changes
  # nothing once the conversation has ended, and the log of an ended
  # conversation takes no record.
  #
  # The text a change brings is checked for secrets here first, in the
  # caller, so that a text that holds one costs Joseph's session process
  # nothing; `Joseph.Memory.write/3` checks the whole file again there.
  defp changed(caller, command, args) do
    if Enum.any?(["file_text", "new_str", "insert_text"], &secret_in?(args[&1])) do
      {:error, :secret}
    else
      case Sessions.while_open(caller.id, fn -> change(caller, command, args) end) do
        {:error, :closed} -> {:error, "this conversation has ended, so nothing was changed"}
        other -> other
      end
    end
  end

  defp secret_in?(text) when is_binary(text), do: Joseph.Secrets.secret?(text)
  defp secret_in?(_other), do: false

  defp change(caller, "create", args) do
    with {:ok, {:file, scope, file}} <- file_target(args["path"], caller),
         {:ok, text} <- string(args, "file_text"),
         existed = Memory.exists?(scope, file),
         {:ok, _} <- Memory.write(scope, file, text) do
      verb = if existed, do: "replaced", else: "created"

      {:ok, "File #{verb}: #{shown(scope, file)}." <> index_hint(scope, file),
       record(caller, "create", scope, file)}
    end
  end

  defp change(caller, "str_replace", args) do
    with {:ok, {:file, scope, file}} <- file_target(args["path"], caller),
         {:ok, old} <- string(args, "old_str"),
         new = if(is_binary(args["new_str"]), do: args["new_str"], else: ""),
         {:ok, content} <- Memory.read(scope, file),
         {:ok, updated} <- replace_once(content, old, new),
         {:ok, _} <- Memory.write(scope, file, updated) do
      {:ok, "The file #{shown(scope, file)} has been edited." <> index_hint(scope, file),
       record(caller, "str_replace", scope, file)}
    end
  end

  defp change(caller, "insert", args) do
    with {:ok, {:file, scope, file}} <- file_target(args["path"], caller),
         {:ok, text} <- string(args, "insert_text"),
         {:ok, content} <- Memory.read(scope, file),
         {:ok, updated} <- insert(content, args["insert_line"], text),
         {:ok, _} <- Memory.write(scope, file, updated) do
      {:ok, "The file #{shown(scope, file)} has been edited." <> index_hint(scope, file),
       record(caller, "insert", scope, file)}
    end
  end

  defp change(caller, "delete", args) do
    with {:ok, {:file, scope, file}} <- file_target(args["path"], caller),
         :ok <- Memory.delete(scope, file) do
      hint =
        if file != Memory.index_name() and
             String.contains?(Memory.index(scope), "(" <> file <> ")"),
           do: " Take its line out of #{shown(scope, Memory.index_name())}.",
           else: ""

      {:ok, "File deleted: #{shown(scope, file)}." <> hint, record(caller, "delete", scope, file)}
    end
  end

  defp change(caller, "rename", args) do
    with {:ok, {:file, from_scope, from}} <- file_target(args["old_path"], caller),
         {:ok, {:file, to_scope, to}} <- file_target(args["new_path"], caller),
         :ok <- Memory.rename(from_scope, from, to_scope, to) do
      {:ok,
       "Renamed #{shown(from_scope, from)} to #{shown(to_scope, to)}. Update the " <>
         "index lines that name it.",
       record(caller, "rename", from_scope, from, %{new_path: shown(to_scope, to)})}
    end
  end

  defp file_target(path, caller) do
    case parse(path, caller, :coordinator) do
      {:ok, {:file, _, _}} = ok -> ok
      {:ok, _} -> {:error, "#{path} is a folder; give a file"}
      error -> error
    end
  end

  defp string(args, key) do
    case args[key] do
      value when is_binary(value) -> {:ok, value}
      _ -> {:error, "#{key} is needed, as a string"}
    end
  end

  defp replace_once(_content, "", _new), do: {:error, "old_str is empty"}

  defp replace_once(content, old, new) do
    case length(String.split(content, old)) - 1 do
      0 -> {:error, "old_str was not found in the file; view it and copy the text exactly"}
      1 -> {:ok, String.replace(content, old, new)}
      n -> {:error, "old_str occurs #{n} times in the file; give more of the text around it"}
    end
  end

  defp insert(content, line, text) when is_integer(line) do
    lines = String.split(content, "\n")

    if line < 0 or line > length(lines) do
      {:error, "insert_line must be between 0 and #{length(lines)}"}
    else
      {before, rest} = Enum.split(lines, line)
      {:ok, Enum.join(before ++ String.split(text, "\n") ++ rest, "\n")}
    end
  end

  defp insert(_content, _line, _text), do: {:error, "insert_line is needed, as a number"}

  defp index_hint(scope, file) do
    if file == Memory.index_name() or
         String.contains?(Memory.index(scope), "(" <> file <> ")"),
       do: "",
       else:
         " It is not in the index yet: add a line for it to #{shown(scope, Memory.index_name())}."
  end

  # Each change is an event in Joseph's log, so the user can see what
  # was written and when. These are its attributes, which `changed/3`
  # has the session write.
  defp record(caller, command, scope, file, extra \\ %{}) do
    %{
      type: "memory_changed",
      sender: "session/#{caller.id}",
      payload: Map.merge(%{command: command, path: shown(scope, file)}, extra)
    }
  end

  defp message({:bad_path, path}),
    do:
      "#{path} is not a memory path: give /memories, /memories/<file>.md, " <>
        "/memories/repos/<name> or /memories/repos/<name>/<file>.md"

  defp message(:path_required), do: "path is needed"
  defp message({:no_such_file, file}), do: "there is no file #{file}"

  defp message({:invalid_name, file}),
    do:
      "#{inspect(file)} is not a memory file name: use letters, digits, ., _ and -, " <>
        "ending in .md"

  defp message({:exists, file}), do: "#{file} exists already"
  defp message({:unknown_repo, name}), do: "no repository called #{name} is configured"
  defp message(:not_text), do: "the file must be UTF-8 text"

  defp message({:too_large, file, limit}),
    do: "#{file} would be over #{limit} bytes; keep one fact to a file, and the index short"

  defp message({:too_many, limit}),
    do: "a memory folder holds at most #{limit} files; merge or delete some first"

  defp message(:secret),
    do:
      "refused: the text looks like it holds a password, token or key, and secrets are " <>
        "never kept in memory. Leave the secret out, or say where it is kept instead"

  defp message({:invalid_memory, file, problem}),
    do:
      "#{file} is not a valid memory: #{problem}. A memory begins:\n---\nname: <slug>\n" <>
        "description: <one line>\ntype: user | feedback | project | reference\n" <>
        "source: user | inferred | task | imported\n---"

  defp message({:file, path, reason}), do: "#{path}: #{inspect(reason)}"
  defp message(other), do: inspect(other)
end
