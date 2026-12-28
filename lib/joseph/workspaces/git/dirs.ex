defmodule Joseph.Workspaces.Git.Dirs do
  @moduledoc """
  Finds the git folders of a checkout by reading files, without running
  git.

  A linked worktree is joined to its repository by three small files, all
  of which a task can write: the worktree's `.git` names its own git
  folder, that folder's `commondir` names the repository's, and its
  `gitdir` names the worktree again. Git follows whatever they say, and
  reads the configuration of the repository it ends up in. So the server
  reads them first, and `find/1` gives an answer only when they agree:

    * `.git` names a folder directly under some repository's `worktrees`
    * that folder's `commondir` names that same repository
    * its `gitdir` names the `.git` it was reached from

  `Joseph.Workspaces.Git.Call` then gives git the folders by name, so that
  git does not look for them again.

  A `.git` that is a symbolic link is refused, and so is a repository's
  own `.git` folder with a `commondir` in it, which git would follow. So
  is a linked worktree whose folder, or a folder above it, has been
  swapped for a link since git wrote its path down: git writes the path
  with every link followed, so a link on it now leads somewhere else.
  """

  @enforce_keys [:git_dir, :common_dir]
  defstruct [:work_tree, :git_dir, :common_dir]

  @typedoc """
  `work_tree` is the top of the checkout (`nil` for a bare repository),
  `git_dir` the folder with its `HEAD` and index, and `common_dir` the
  repository's shared one. The last two are the same unless the checkout
  is a linked worktree.
  """
  @type t :: %__MODULE__{
          work_tree: String.t() | nil,
          git_dir: String.t(),
          common_dir: String.t()
        }

  # The most that is read of one of these files. Each holds one path.
  @limit 8_192

  @doc """
  The git folders of the checkout that `dir` is in, looked for in `dir`
  and then in each folder above it, as git does. Returns `{:ok, dirs}`,
  `{:error, :none}` when there is no repository, or `{:error, reason}`
  with words for what is wrong. Symbolic links on the way to `dir` are
  followed first, so the answer is in the terms git writes down itself.
  """
  @spec find(String.t()) :: {:ok, t()} | {:error, :none | String.t()}
  def find(dir), do: dir |> real() |> look()

  @doc "Whether `dirs` are those of a linked worktree."
  @spec linked?(t()) :: boolean()
  def linked?(%__MODULE__{git_dir: git_dir, common_dir: common_dir}), do: git_dir != common_dir

  @doc """
  `path` with every symbolic link on it followed, as `realpath -m` gives
  it: what does not exist is kept as it is. A `..` is taken where the
  kernel takes it, from the folder the names before it really led to, so
  a link followed by `..` ends up where opening the path would.
  """
  @spec real(String.t()) :: String.t()
  def real(path) do
    {real, _places} = walk(path)
    real
  end

  @doc """
  Every name the way to `path` passes, the symbolic links among them and
  the names those lead through, each in the folder that really holds it.
  Whoever can write to one of those folders can make `path` lead
  somewhere else. It follows links as `real/1` does.
  """
  @spec passed(String.t()) :: [String.t()]
  def passed(path) do
    {_real, places} = walk(path)
    places
  end

  # One walk for both, so that they cannot differ.
  defp walk(path), do: path |> whole_path() |> Path.split() |> step("/", 0, [])

  defp whole_path("~" <> _ = path), do: Path.expand(path)
  defp whole_path(path), do: Path.absname(path)

  defp step([], done, _links, places), do: {done, places}
  defp step(["/" | rest], _done, links, places), do: step(rest, "/", links, places)
  defp step(["." | rest], done, links, places), do: step(rest, done, links, places)
  defp step([".." | rest], done, links, places), do: step(rest, Path.dirname(done), links, places)

  defp step([name | rest], done, links, places) do
    here = Path.join(done, name)

    case File.read_link(here) do
      # An absolute target begins with "/", which starts again from there.
      {:ok, target} when links < 40 ->
        step(Path.split(target) ++ rest, done, links + 1, [here | places])

      _ ->
        step(rest, here, links, [here | places])
    end
  end

  defp look(dir) do
    dot_git = Path.join(dir, ".git")

    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} -> main(dir, dot_git)
      {:ok, %File.Stat{type: :regular}} -> named(dir, dot_git)
      {:ok, _other} -> {:error, "#{dot_git} is neither a folder nor a file"}
      {:error, _} -> above(dir)
    end
  end

  defp above(dir) do
    cond do
      repository?(dir) -> whole(nil, dir)
      Path.dirname(dir) == dir -> {:error, :none}
      true -> look(Path.dirname(dir))
    end
  end

  defp main(dir, dot_git) do
    if repository?(dot_git),
      do: whole(dir, dot_git),
      else: {:error, "#{dot_git} is not a git repository"}
  end

  # A repository's own folder has no `commondir`.
  defp whole(work_tree, git_dir) do
    case File.lstat(Path.join(git_dir, "commondir")) do
      {:error, :enoent} ->
        {:ok, %__MODULE__{work_tree: work_tree, git_dir: git_dir, common_dir: git_dir}}

      _ ->
        {:error, "#{git_dir} has a commondir file, which a repository's own folder does not"}
    end
  end

  # A `.git` file: a linked worktree's, or that of a submodule or of a
  # checkout made with `--separate-git-dir`, whose folder is a whole
  # repository.
  defp named(dir, dot_git) do
    with {:ok, "gitdir: " <> target} <- line(dot_git),
         git_dir = target |> Path.absname(dir) |> real(),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(git_dir) do
      if Path.basename(Path.dirname(git_dir)) == "worktrees",
        do: linked(dir, dot_git, git_dir),
        else: separate(dir, dot_git, git_dir)
    else
      _ -> {:error, "#{dot_git} does not name a git folder"}
    end
  end

  defp separate(dir, dot_git, git_dir) do
    if repository?(git_dir),
      do: whole(dir, git_dir),
      else: {:error, "#{dot_git} does not name a git repository"}
  end

  defp linked(dir, dot_git, git_dir) do
    common_dir = git_dir |> Path.dirname() |> Path.dirname()

    with {:common, {:ok, common}} <- {:common, line(Path.join(git_dir, "commondir"))},
         {:common, true} <- {:common, same?(Path.absname(common, git_dir), common_dir)},
         {:back, {:ok, back}} <- {:back, line(Path.join(git_dir, "gitdir"))},
         back = Path.absname(back, git_dir),
         {:back, true} <- {:back, same?(back, dot_git)},
         # Git writes the path with no links in it. One that has a link in
         # it now has had its folder, or one above, swapped for a link to
         # somewhere else.
         {:link, true} <- {:link, real(back) == Path.expand(back)},
         {:whole, true} <- {:whole, repository?(common_dir)} do
      {:ok, %__MODULE__{work_tree: dir, git_dir: git_dir, common_dir: common_dir}}
    else
      {:common, _} -> {:error, "#{git_dir}/commondir does not name the repository it is in"}
      {:back, _} -> {:error, "#{git_dir} belongs to another worktree than #{dir}"}
      {:link, _} -> {:error, "the folder #{git_dir}/gitdir names has been replaced by a link"}
      {:whole, _} -> {:error, "#{common_dir} is not a git repository"}
    end
  end

  # What git itself asks of a folder before it takes it for a repository.
  defp repository?(dir) do
    match?({:ok, _}, File.lstat(Path.join(dir, "HEAD"))) and
      File.dir?(Path.join(dir, "objects")) and File.dir?(Path.join(dir, "refs"))
  end

  # The one line of a small regular file, without its line end.
  defp line(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @limit <- File.lstat(path),
         {:ok, text} <- File.read(path),
         text = String.trim_trailing(text, "\n"),
         true <- String.valid?(text) and text != "" and not String.contains?(text, ["\n", "\0"]) do
      {:ok, text}
    else
      _ -> :error
    end
  end

  # Whether two paths name the same thing, links on the way followed.
  defp same?(a, b) do
    with {:ok, %File.Stat{} = one} <- File.stat(a),
         {:ok, %File.Stat{} = two} <- File.stat(b) do
      one.inode == two.inode and one.major_device == two.major_device
    else
      _ -> false
    end
  end
end
