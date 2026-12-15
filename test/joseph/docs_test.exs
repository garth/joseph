defmodule Joseph.DocsTest do
  @moduledoc """
  Keeps `CLAUDE.md` and the build notes in `docs/architecture/` honest
  about the code they name. Every module, `Module.function/arity` and
  repository path they put in code formatting must still exist, so a
  rename or a removal fails here until the notes are brought up to date.

  It checks names, not prose: a sentence can still be wrong about what a
  function does. A name that is written short (`Workspaces.occupy/2`) is
  looked up among the application's modules by its ending.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @files ["CLAUDE.md" | Path.wildcard(Path.join(@root, "docs/architecture/*.md"))]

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
    Joseph.PubSub
  )

  # Files the notes name that are a developer's own and not in git.
  @local_files ~w(android/local.properties)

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
        if span in @local_files or File.exists?(Path.join(@root, span)),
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
      in_source?(module, name)
  end

  defp in_source?(module, name) do
    with source when is_list(source) <- module.module_info(:compile)[:source],
         {:ok, text} <- File.read(List.to_string(source)) do
      Regex.match?(
        ~r/^\s*def(?:p|macro|macrop|delegate)?\s+#{Regex.escape(name)}(?=[\s(,]|$)/m,
        text
      )
    else
      _ -> false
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
