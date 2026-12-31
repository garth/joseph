defmodule Joseph.Harness.OpenCode.ProjectFiles do
  @moduledoc """
  The Claude Code files an OpenCode worker is given from its project, and
  the user's personal ones, which it is not.

  `OPENCODE_DISABLE_CLAUDE_CODE` turns off both, so the server hands the
  project's back. `rules/2` reads each `CLAUDE.md` from the working folder
  up to the root of the checkout, once, at launch, and gives the text, so
  OpenCode has no name to look up again. `skills/2` gives the
  `.claude/skills` folders by their full paths, because a skill's own
  files are used from where they are.

  A file or folder is looked at with its links followed. One that is
  outside the checkout, or is a personal one, is left out by itself, with a
  warning in the log. A `CLAUDE.md` with a second name (a hard link) is left
  out as well, as `Joseph.VerifiedFile` refuses it. In place of one that is
  too large the worker is given a line that says so.

  Both give nothing when the operator has turned OpenCode's project
  settings off (`project?/1`).

  `personal/2` names what is personal. The plugin
  (`priv/opencode/plugin.js`) takes those out of every request, whichever
  way OpenCode came to read them.
  """

  alias Joseph.VerifiedFile
  alias Joseph.Workspaces.Git.Dirs

  require Logger

  # The most that is read of one CLAUDE.md.
  @limit 1_000_000

  @leads_out "it leads out of the project or to the user's own files"

  @doc "The root of the checkout `cwd` is in, or `cwd` when it is in none, with links followed."
  def root(cwd) do
    cwd = Dirs.real(cwd)

    case Dirs.find(cwd) do
      {:ok, %{work_tree: top}} when is_binary(top) -> top
      _ -> cwd
    end
  end

  @doc """
  The text of the project's `CLAUDE.md` files, the nearest first and each
  under a line that names it as OpenCode names its own, or `nil` when there
  are none. One that is the same file as an `AGENTS.md` of the project is
  left out, since OpenCode reads that itself.
  """
  def rules(cwd, env) do
    root = root(cwd)
    personal = personal(root, env)
    folders = if project?(env), do: folders(cwd, root), else: []
    agents = for dir <- folders, do: Dirs.real(Path.join(dir, "AGENTS.md"))

    files =
      for dir <- folders,
          path = Path.join(dir, "CLAUDE.md"),
          match?({:ok, _}, File.lstat(path)),
          real = Dirs.real(path),
          real not in agents,
          do: {path, real}

    texts =
      for {path, real} <- Enum.uniq_by(files, &elem(&1, 1)),
          {:ok, text} <- [read(path, real, root, personal)],
          String.trim(text) != "",
          do: "Instructions from: #{path}\n#{text}"

    if texts != [], do: Enum.join(texts, "\n\n")
  end

  defp read(path, real, root, personal) do
    result =
      if project_file?(real, root, personal),
        do: VerifiedFile.read_whole(root, Path.split(Path.relative_to(real, root)), @limit),
        else: {:error, @leads_out}

    case result do
      {:ok, text} ->
        if String.valid?(text), do: {:ok, text}, else: left_out(path, "it is not UTF-8 text")

      {:error, {:too_large, _size}} ->
        left_out(path, "it is larger than #{@limit} bytes")

        {:ok,
         "(The Joseph server left this file out because it is larger than #{@limit} bytes. " <>
           "Read the parts of it that bear on your work.)"}

      {:error, reason} when is_binary(reason) ->
        left_out(path, reason)

      {:error, reason} ->
        left_out(path, inspect(reason))
    end
  end

  @doc """
  The project's `.claude/skills` folders. The nearest is last, because
  OpenCode takes the later of two skills with one name.
  """
  def skills(cwd, env) do
    root = root(cwd)
    personal = personal(root, env)

    folders = if project?(env), do: Enum.reverse(folders(cwd, root)), else: []

    folders
    |> Enum.map(&Path.join(&1, ".claude/skills"))
    |> Enum.filter(&File.dir?/1)
    |> Enum.filter(fn path ->
      keep? = project_file?(Dirs.real(path), root, personal)
      if not keep?, do: left_out(path, @leads_out)
      keep?
    end)
  end

  defp left_out(path, reason) do
    Logger.warning("OpenCode is not given #{inspect(path)}: #{reason}")
    :error
  end

  @doc """
  The user's personal Claude Code files and folders, for a checkout at
  `root`: `CLAUDE.md`, `skills` and `rules` in `~/.claude`, and in
  `CLAUDE_CONFIG_DIR` when that is set, and the `CLAUDE.md` of each folder
  above the checkout. Each is given by its name and, when it is a link, by
  what it leads to.
  """
  def personal(root, env) do
    home = var(env, "HOME") || System.user_home()

    config = [home && Path.join(home, ".claude"), var(env, "CLAUDE_CONFIG_DIR")]

    own =
      for dir <- config,
          dir not in [nil, ""],
          name <- ~w(CLAUDE.md skills rules),
          do: Path.expand(Path.join(dir, name))

    above = for dir <- above(root), do: Path.join(dir, "CLAUDE.md")

    Enum.uniq(Enum.flat_map(own ++ above, &[&1, Dirs.real(&1)]))
  end

  @doc """
  Whether OpenCode reads a project's own settings and rules. It does unless
  `OPENCODE_CONFIG_PROJECT_DISABLE`, or when that is not set
  `OPENCODE_DISABLE_PROJECT_CONFIG`, is `1` or `true`.
  """
  def project?(env) do
    value =
      var(env, "OPENCODE_CONFIG_PROJECT_DISABLE") || var(env, "OPENCODE_DISABLE_PROJECT_CONFIG")

    String.downcase(value || "") not in ["1", "true"]
  end

  # The agent has the server's environment with `env` laid over it.
  defp var(env, name), do: Map.get(env, name) || System.get_env(name)

  defp folders(cwd, root), do: up(Dirs.real(cwd), root)

  defp up(root, root), do: [root]
  defp up(dir, root), do: [dir | up(Path.dirname(dir), root)]

  defp above("/"), do: []
  defp above(dir), do: up(Path.dirname(dir), "/")

  defp project_file?(real, root, personal),
    do: within?(real, root) and not Enum.any?(personal, &within?(real, &1))

  defp within?(path, dir), do: List.starts_with?(Path.split(path), Path.split(dir))
end
