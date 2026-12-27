defmodule Joseph.DocsTest do
  @moduledoc """
  Keeps `CLAUDE.md`, the build notes in `docs/architecture/` and this
  repository's own skills honest about the code they name. Every module,
  `Module.function/arity` and repository path they put in code formatting
  must still exist, so a rename or a removal fails here until the notes are
  brought up to date.

  It checks names, not prose: a sentence can still be wrong about what a
  function does. A name that is written short (`Workspaces.occupy/2`) is
  looked up among the application's modules by its ending.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  # The humanizer is a copy of someone else's skill.
  @skills @root
          |> Path.join(".claude/skills/*/*.md")
          |> Path.wildcard(match_dot: true)
          |> Enum.reject(&String.contains?(&1, "/humanizer/"))
  @files ["CLAUDE.md" | Path.wildcard(Path.join(@root, "docs/architecture/*.md"))] ++ @skills

  # Folders a path in the notes can begin with.
  @path ~r/\A(?:lib|test|assets|config|priv|dev|docs|nix|android|\.github|\.claude)\/[\w.\/-]*[\w]\z/
  @module ~r/\A(?:[A-Z]\w*)(?:\.[A-Z]\w*)*\z/
  @function ~r/\A((?:[A-Z]\w*)(?:\.[A-Z]\w*)*)\.([a-z_]\w*[?!]?)\/(\d+)\z/

  # Names of registered processes and of test stubs, which look like
  # modules and are not.
  @not_modules ~w(
    Joseph.Sessions.Registry
    Joseph.Sessions.Supervisor
    Joseph.Sessions.TaskSupervisor
    Joseph.Sessions.CleanupSupervisor
    Joseph.Dictation.Registry
    Joseph.Dictation.Engines
    Joseph.Phone.Registry
    Joseph.Push.TaskSupervisor
    Joseph.PubSub
  )

  # Files and folders the notes name that are a developer's own and not
  # in git: they exist on one machine and not in a fresh clone.
  @local_files ~w(android/local.properties dev/screenshots/node_modules)

  test "the modules, functions and paths the notes name exist" do
    modules = app_modules()

    problems =
      for file <- @files,
          path = Path.expand(file, @root),
          span <- spans(File.read!(path)),
          problem = check(span, modules),
          do: "#{Path.relative_to(path, @root)}: `#{span}` #{problem}"

    assert problems == [], Enum.join(Enum.uniq(problems), "\n")
  end

  # A path is in the repository when git tracks it, or a file under it.
  # A fresh clone has no ignored files, so what is on disk is not the test.
  defp tracked?(path) do
    case tracked_paths() do
      nil ->
        File.exists?(Path.join(@root, path))

      set ->
        MapSet.member?(set, path) or
          Enum.any?(set, &String.starts_with?(&1, path <> "/"))
    end
  end

  defp tracked_paths do
    case :persistent_term.get({__MODULE__, :tracked}, :unset) do
      :unset ->
        paths = git_files()
        :persistent_term.put({__MODULE__, :tracked}, paths)
        paths

      paths ->
        paths
    end
  end

  defp git_files do
    case System.cmd("git", ["ls-files", "-z"], cd: @root, stderr_to_stdout: true) do
      {out, 0} -> out |> String.split("\0", trim: true) |> MapSet.new()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # A merge that was committed with its conflicts unresolved leaves both
  # sides in the file, which reads as text and breaks nothing else.
  test "no Markdown file holds a merge conflict marker" do
    files =
      case git_files() do
        nil ->
          Path.wildcard(Path.join(@root, "{*.md,docs/**/*.md}"))

        set ->
          set |> Enum.filter(&String.ends_with?(&1, ".md")) |> Enum.map(&Path.join(@root, &1))
      end

    assert Enum.any?(files, &String.ends_with?(&1, "docs/README.md"))

    marked =
      for file <- files,
          File.regular?(file),
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          conflict_marker?(line),
          do: "#{Path.relative_to(file, @root)}:#{number}"

    assert marked == []
  end

  test "a line that opens or closes a conflict is a marker, and a rule of equals signs is not" do
    assert conflict_marker?("<<<<<<< HEAD")
    assert conflict_marker?(">>>>>>> origin/master")
    assert conflict_marker?("||||||| merged common ancestors")
    refute conflict_marker?("=======")
    refute conflict_marker?("    <<<<<<< HEAD")
  end

  defp conflict_marker?(line), do: Regex.match?(~r/\A(?:<{7}|>{7}|\|{7})(?: |\z)/, line)

  test "the skills are among the files checked" do
    assert Enum.any?(@files, &String.ends_with?(&1, "audit-joseph-security/SKILL.md"))
    assert Enum.any?(@files, &String.ends_with?(&1, "run-joseph-locally/SKILL.md"))
    assert Enum.any?(@files, &String.ends_with?(&1, "finish-joseph-change/SKILL.md"))
  end

  # Codex and Copilot read skills from .agents/skills.
  test "the skills are found under .agents too" do
    assert File.read_link(Path.join(@root, ".agents/skills")) == {:ok, "../.claude/skills"}
  end

  test "a function named with the wrong arity is a problem" do
    modules = app_modules()

    assert check("Joseph.Sessions.while_open/2", modules) == nil
    assert check("Joseph.Sessions.while_open/9", modules) =~ "is not defined"
  end

  # The code spans of a Markdown text, fenced blocks left out.
  defp spans(text) do
    text
    |> String.split(~r/^\s*(?:```|~~~).*$/m)
    |> Enum.take_every(2)
    |> Enum.flat_map(&Regex.scan(~r/`([^`\n]+)`/, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.uniq()
  end

  defp check(span, modules) do
    cond do
      match = Regex.run(@function, span) ->
        [_, module, name, arity] = match
        function_problem(module, name, String.to_integer(arity), modules)

      Regex.match?(@path, span) ->
        if span in @local_files or tracked?(span),
          do: nil,
          else: "is not a file in the repository"

      Regex.match?(@module, span) and String.contains?(span, ".") ->
        if span in @not_modules or resolve(span, modules) != [],
          do: nil,
          else: "is not a module"

      true ->
        nil
    end
  end

  defp function_problem(module, name, arity, modules) do
    case resolve(module, modules) do
      [] ->
        "names a module that does not exist"

      found ->
        if Enum.any?(found, &defines?(&1, name, arity)),
          do: nil,
          else: "is not defined in #{Enum.map_join(found, " or ", &inspect/1)}"
    end
  end

  # The modules a name can mean: itself when it is one, and every module
  # of the application whose name ends with it (`Config.key/1` is
  # `Joseph.Harness.Codex.Config`'s, not Elixir's `Config`).
  defp resolve(name, modules) do
    literal = Module.concat([name])
    short = Enum.filter(modules, &String.ends_with?(inspect(&1), "." <> name))

    if Code.ensure_loaded?(literal), do: [literal | short], else: short
  end

  # Public functions and macros by export, private ones by their source.
  defp defines?(module, name, arity) do
    atom = String.to_atom(name)

    function_exported?(module, atom, arity) or macro_exported?(module, atom, arity) or
      in_source?(module, name, arity)
  end

  defp in_source?(module, name, arity) do
    with source when is_list(source) <- module.module_info(:compile)[:source],
         {:ok, text} <- File.read(List.to_string(source)) do
      ~r/^\s*def(?:p|macro|macrop|delegate)?\s+#{Regex.escape(name)}(?=[\s(,]|$)/m
      |> Regex.scan(text, return: :index)
      |> Enum.any?(fn [{start, len}] ->
        rest = binary_part(text, start + len, byte_size(text) - start - len)
        arity in arities(rest)
      end)
    else
      _ -> false
    end
  end

  # The arities a definition allows, read from the text after its name:
  # the parenthesised arguments, or none. Arguments with a default
  # (`\\`) can be left out, so the range runs from the ones without to all.
  defp arities("(" <> rest) do
    args = rest |> balanced(1, []) |> split_args()
    total = length(args)
    defaults = Enum.count(args, &String.contains?(&1, "\\\\"))
    Enum.to_list((total - defaults)..total//1)
  end

  defp arities(_), do: [0]

  # The text up to the parenthesis that closes the one already open.
  defp balanced(<<c, rest::binary>>, depth, acc) when c in [?(, ?[, ?{],
    do: balanced(rest, depth + 1, [c | acc])

  defp balanced(<<?), _::binary>>, 1, acc),
    do: acc |> Enum.reverse() |> List.to_string()

  defp balanced(<<c, rest::binary>>, depth, acc) when c in [?), ?], ?}],
    do: balanced(rest, depth - 1, [c | acc])

  defp balanced(<<c, rest::binary>>, depth, acc), do: balanced(rest, depth, [c | acc])
  defp balanced(<<>>, _, acc), do: acc |> Enum.reverse() |> List.to_string()

  # Arguments split at the commas that are not inside brackets.
  defp split_args(args) do
    if String.trim(args) == "" do
      []
    else
      {parts, current, _} =
        args
        |> String.to_charlist()
        |> Enum.reduce({[], [], 0}, fn
          c, {parts, cur, depth} when c in [?(, ?[, ?{] -> {parts, [c | cur], depth + 1}
          c, {parts, cur, depth} when c in [?), ?], ?}] -> {parts, [c | cur], depth - 1}
          ?,, {parts, cur, 0} -> {[Enum.reverse(cur) | parts], [], 0}
          c, {parts, cur, depth} -> {parts, [c | cur], depth}
        end)

      Enum.reverse([Enum.reverse(current) | parts]) |> Enum.map(&List.to_string/1)
    end
  end

  defp app_modules do
    {:ok, modules} = :application.get_key(:joseph, :modules)
    support = for {module, _} <- :code.all_loaded(), joseph?(module), do: module
    Enum.each(modules, &Code.ensure_loaded/1)
    Enum.uniq(modules ++ support)
  end

  defp joseph?(module) do
    name = Atom.to_string(module)
    String.starts_with?(name, "Elixir.Joseph")
  end
end
