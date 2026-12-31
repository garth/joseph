defmodule Joseph.Workspaces.Git do
  @moduledoc """
  The git commands the server runs to manage worktrees. They run through
  `Joseph.Workspaces.Git.Call`, which keeps a repository from choosing
  programs for the server to run.
  """

  require Logger

  alias Joseph.Workspaces.Git.{Call, Dirs}

  @doc "Runs git in `dir`. Returns `:ok` or `{:error, {:git, output}}`."
  def run(dir, args) do
    with {:ok, _output} <- output(dir, args), do: :ok
  end

  @doc "Runs git in `dir`. Returns `{:ok, output}` or `{:error, {:git, output}}`."
  def output(dir, args) do
    case output_or_refused(dir, args) do
      {:refused, reason} -> {:error, {:git, reason}}
      result -> result
    end
  end

  # As `output/2`, with a command the server would not run given as
  # `{:refused, reason}`, in the server's own words.
  defp output_or_refused(dir, args, opts \\ []) do
    limit = timeout(args)

    case Call.run(dir, args, [timeout: limit] ++ opts) do
      {:refused, reason} ->
        {:refused, reason}

      {output, 0} ->
        {:ok, output}

      {output, _status} ->
        {:error, {:git, String.trim(output)}}

      :timeout ->
        {:error, {:git, "git #{hd(args)} gave no answer in #{words(limit)}"}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  # Every git command has an end, so that one that hangs (on the network,
  # or on a lock) cannot hold up whoever asked. Command.run/3 stops the
  # program itself when the time is up, and what it started.
  #
  # Commands that talk to a remote give up after `config :joseph,
  # :git_timeout` (a minute by default): a remote that has not answered in
  # that time is not going to. Every other command works on local files,
  # where how long it takes depends on the size of the tree (`status`,
  # `worktree add`), so it gets the longer `:git_local_timeout` (ten
  # minutes), which is there only to end a hang.
  defp timeout(args) do
    if Call.kind(args) == :network,
      do: Application.get_env(:joseph, :git_timeout, 60_000),
      else: Application.get_env(:joseph, :git_local_timeout, 600_000)
  end

  defp words(ms) when ms < 1000, do: "#{ms} ms"
  defp words(ms), do: "#{div(ms, 1000)} seconds"

  @doc """
  Whether the server can run git confined to one folder, which a task's
  own repository needs (`confined/3`).
  """
  def confined?, do: Call.confined?()

  @doc """
  Runs git in a repository the server only ever sees confined
  (`Joseph.Workspaces.Git.Call.confined/3`, which has the options): a
  sandboxed task's own, or the listed checkout while commits pass
  between the two. Returns `{:ok, output}` or `{:error, {:git, output}}`.

  The output of a failure can hold what a task wrote, so a caller logs
  it and says what went wrong in the server's own words.
  """
  def confined(dir, args, opts \\ []) do
    limit = Application.get_env(:joseph, :git_local_timeout, 600_000)

    case Call.confined(dir, args, [timeout: limit] ++ opts) do
      {:refused, reason} -> {:error, {:git, reason}}
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:git, String.trim(output)}}
      :timeout -> {:error, {:git, "git #{hd(args)} gave no answer in #{words(limit)}"}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  @carried "commits"

  @doc """
  Runs `fun` with a new folder of the server's own, for what carries
  commits from one repository to another, and removes the folder
  afterwards. `{:error, {:git, reason}}` when it cannot be made.
  """
  def with_folder(fun) do
    case Call.with_folder(fun) do
      {:refused, reason} -> {:error, {:git, reason}}
      result -> result
    end
  end

  @doc """
  Writes a bundle, the file that carries commits, in `folder` with the
  commits `revs` name in the repository at `dir`, which is only read:
  the listed checkout with `:listed`, and one a task wrote otherwise. A
  revision that the repository lacks is passed over, so `revs` can end
  with `--not` and the ids of commits the other side already has. `:ok`,
  `:empty` when there is no commit to carry, or `{:error, {:git,
  output}}`.
  """
  def bundle(dir, folder, revs, how \\ :none) when how in [:none, :listed] do
    args = ["bundle", "create", "--quiet", Path.join(folder, @carried), "--ignore-missing" | revs]

    case confined(dir, args, write: how, folder: {:write, folder}) do
      {:ok, _output} ->
        :ok

      {:error, {:git, output}} = error ->
        if output =~ "Refusing to create empty bundle", do: :empty, else: error
    end
  end

  @doc """
  Makes an empty repository with no checkout in `folder`, beside nothing
  else, for `take/4` to fill and to be taken from in turn. Its settings
  are git's own, and its ids are of the kind `format` names
  (`object_format/1`).
  """
  def empty(folder, format) do
    path = Path.join(folder, @carried)

    with :ok <- File.mkdir(path),
         {:ok, _output} <-
           confined(
             path,
             ["init", "--quiet", "--bare", "--template=", "--object-format=" <> format],
             write: :all
           ) do
      {:ok, path}
    else
      {:error, {:git, _output}} = error -> error
      {:error, reason} -> {:error, {:git, "the folder could not be made: #{inspect(reason)}"}}
    end
  end

  @doc """
  Takes into the repository at `dir` the commits that `folder` carries,
  as a bundle or as the repository `empty/1` made there, and sets the
  refs that `refspecs` name. `write` is `:all` for a repository git may
  write all of, and `:git` for the listed checkout, where only the git
  folder is written and every object that comes in is checked.
  """
  def take(dir, folder, refspecs, write) do
    args =
      ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules"] ++
        ["--", Path.join(folder, @carried) | refspecs]

    with {:ok, _output} <- confined(dir, args, write: write, folder: {:read, folder}), do: :ok
  end

  @doc "The kind of ids the repository in `dir` has: `sha1` or `sha256`."
  def object_format(dir) do
    case output(dir, ["rev-parse", "--show-object-format"]) do
      {:ok, "sha256" <> _} -> "sha256"
      _sha1_or_unknown -> "sha1"
    end
  end

  @id ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/
  # Whatever git takes in a ref's name, which is any byte but these.
  @ref ~r/\Arefs\/[^\x00-\x20\x7f~^:?*\[\\]+\z/

  @doc """
  The refs of the repository at `dir` that `args` pick out, as
  `git for-each-ref` takes them: a map of each ref's full name to the id
  of what it points at. With `:confined` git runs as `confined/3` runs
  it, for a repository a task wrote. A line that is not an id and a
  name git takes for a ref is left out, and more than #{5000} refs are an error.
  """
  def refs(dir, args, how \\ :listed) do
    args = ["for-each-ref", "--format=%(objectname) %(refname)" | args]

    with {:ok, listing} <- if(how == :confined, do: confined(dir, args), else: output(dir, args)) do
      lines = String.split(listing, "\n", trim: true)

      if length(lines) > 5000,
        do: {:error, {:git, "the repository has more refs than the server reads"}},
        else: {:ok, lines |> Enum.flat_map(&ref_line/1) |> Map.new()}
    end
  end

  defp ref_line(line) do
    with [id, name] <- String.split(line, " ", parts: 2),
         true <- id =~ @id and name =~ @ref and not String.contains?(name, ["..", "@{"]) do
      [{name, id}]
    else
      _other -> []
    end
  end

  @doc """
  The one line that `output` is, without the line's end. Nothing else is
  taken off: a branch's name can begin or end with a character that
  `String.trim/1` counts as a space.
  """
  def line(output), do: String.trim_trailing(output, "\n")

  @doc "Whether `text` is a commit's id, written out in full."
  def id?(text), do: is_binary(text) and text =~ @id

  @doc """
  What the worktree at `dir` holds that exists nowhere else. `branch` is
  the branch the worktree was made for.

  Returns `{:ok, %{uncommitted: paths, unpushed: count, remote?: boolean}}`:

    * `uncommitted` lists the files with changes that are not committed,
      and the files git neither tracks nor ignores
    * `unpushed` counts the commits on `branch`, or on whatever is checked
      out, that are on no remote and on no other local branch. A branch
      that has only what it was created from therefore counts none, even
      when the branch it came from is itself ahead of the remote.
    * `remote?` says whether the repository has a remote to push to

  Nothing is fetched, so the answer is about what this machine last saw of
  the remote, which a push brings up to date.
  """
  def unsaved(dir, branch) do
    with {:ok, status} <- output(dir, ["status", "--porcelain"]),
         {:ok, remotes} <- output(dir, ["remote"]),
         {:ok, count} <- output(dir, ["rev-list", "--count" | mine(dir, branch)]) do
      {:ok,
       %{
         uncommitted: status |> String.split("\n", trim: true) |> Enum.map(&porcelain_path/1),
         unpushed: count |> String.trim() |> String.to_integer(),
         remote?: String.trim(remotes) != ""
       }}
    end
  end

  @doc "Whether a remote has a branch called `branch`, as far as this machine has seen."
  def pushed?(dir, branch) do
    match?(
      {:ok, refs} when refs != "",
      output(dir, ["for-each-ref", "--format=%(refname)", "refs/remotes/*/" <> branch])
    )
  end

  # The revisions that pick out the commits only this worktree's branch has.
  defp mine(dir, branch) do
    current =
      case output(dir, ["symbolic-ref", "--quiet", "--short", "HEAD"]) do
        {:ok, name} -> line(name)
        _detached -> nil
      end

    own = Enum.uniq(for name <- [branch, current], is_binary(name), name != "", do: name)
    tips = for name <- own, branch_exists?(dir, name), do: "refs/heads/" <> name

    ["HEAD" | tips] ++
      ["--not", "--remotes"] ++ Enum.map(own, &("--exclude=" <> &1)) ++ ["--branches"]
  end

  # A line of `git status --porcelain` is two status letters, a space and
  # the path.
  defp porcelain_path(line), do: String.slice(line, 3..-1//1)

  @doc """
  The settings in the user's configuration file `file` and the files it
  includes, as `{:ok, [{key, value}]}` in git's order, or `:error` when
  git could not read it. A file that is not there has none.
  """
  def file_settings(file),
    do: Call.file_settings(file, Application.get_env(:joseph, :git_local_timeout, 600_000))

  @doc "Whether `dir` is in a git repository whose files are in order."
  def repository?(dir), do: File.dir?(dir) and match?({:ok, _}, Dirs.find(dir))

  @doc "Whether `name` is a name git accepts for a branch."
  def valid_branch?(name), do: run(nil, ["check-ref-format", "--branch", name]) == :ok

  def branch_exists?(dir, branch) do
    run(dir, ["show-ref", "--verify", "--quiet", "refs/heads/" <> branch]) == :ok
  end

  @doc """
  Adds a worktree at `path` on `branch`. A branch that does not exist yet
  is created from `base`, or from the repository's current commit when
  `base` is `nil`. It does not track `base`.
  """
  def add_worktree(dir, path, branch, base \\ nil) do
    cond do
      branch_exists?(dir, branch) -> run(dir, ["worktree", "add", path, branch])
      base -> run(dir, ["worktree", "add", "--no-track", "-b", branch, path, base])
      true -> run(dir, ["worktree", "add", "-b", branch, path])
    end
  end

  @doc """
  The remote a repository pushes to: `origin` when it has one, or failing
  that its first remote. `nil` when it has none.
  """
  def remote(dir) do
    case output(dir, ["remote"]) do
      {:ok, remotes} ->
        names = String.split(remotes, "\n", trim: true)
        if "origin" in names, do: "origin", else: List.first(names)

      _ ->
        nil
    end
  end

  @doc """
  Fetches from `remote`. This talks to the network, so it is given up
  after `config :joseph, :git_timeout` milliseconds (a minute by default).
  """
  def fetch(dir, remote), do: run(dir, ["fetch", "--quiet", "--", remote])

  @doc """
  Fetches from `remote` as `fetch/2` does, for a caller that passes on
  what went wrong. A fetch the server would not run is `{:refused,
  reason}`, and one that failed is `{:failed, reason}`, which is also
  logged. Either reason is one of the server's own sentences and holds
  nothing that git, the remote or the repository wrote.
  """
  def fetch_or_refused(dir, remote), do: fetched(dir, ["fetch", "--quiet", "--", remote])

  defp fetched(dir, args) do
    case output_or_refused(dir, args) do
      {:ok, _output} ->
        :ok

      {:refused, reason} ->
        {:refused, reason}

      {:error, {:git, output}} ->
        reason = why_failed(output)
        Logger.warning("The server's git could not fetch in #{dir}, because #{reason}")
        {:failed, reason}
    end
  end

  @doc """
  Looks at what `remote` has for a sandboxed task: fetches its branches
  and tags as `fetch_or_refused/2` does, but under names that are the
  server's own (`Joseph.Workspaces.Git.Call.seen/1`), and drops those the
  remote no longer has. None of the checkout's branches, tags and
  remote-tracking refs change.

  A look that worked leaves a mark for the remote and its address
  (`observed?/2`), so that a remote with nothing in it differs from one
  the server never saw, and so does one whose address has changed since.
  """
  def look(dir, remote) do
    mark = mark(dir, remote)

    # `--refmap=` keeps git from bringing the remote-tracking refs up to
    # date on the way, which can fail over one the remote has dropped.
    args =
      ~w(fetch --quiet --prune --no-prune-tags --no-tags --refmap= --) ++ [remote]

    # The mark of another address goes first: a look that ends half-way
    # leaves none.
    with :ok <- unmark(dir, remote, mark),
         :ok <- fetched(dir, args),
         true <- mark(dir, remote) == mark || {:refused, "the remote's address just changed"},
         {:ok, tree} <-
           confined(dir, ["hash-object", "-t", "tree", "-w", "/dev/null"], write: :git),
         {:ok, _} <- confined(dir, ["update-ref", mark, line(tree)], write: :git) do
      :ok
    else
      {:error, {:git, output}} ->
        Logger.warning("The server could not note what it saw of a remote in #{dir}: #{output}")
        {:refused, "the server could not note in the checkout that it saw the remote"}

      refused_or_failed ->
        refused_or_failed
    end
  end

  @doc "Whether the last look at `remote` that worked (`look/2`) was at the address it has now."
  def observed?(dir, remote) do
    mark = mark(dir, remote)
    match?({:ok, %{^mark => _}}, refs(dir, [marks(remote)]))
  end

  defp marks(remote), do: "refs/joseph/observed/#{remote}/"

  # The address can hold a sign-in, so the name has only its hash.
  defp mark(dir, remote) do
    address = remote_url(dir, remote) || ""
    marks(remote) <> Base.encode16(:crypto.hash(:sha256, address), case: :lower)
  end

  defp unmark(dir, remote, mark) do
    with {:ok, held} <- refs(dir, [marks(remote)]) do
      held
      |> Map.keys()
      |> List.delete(mark)
      |> Enum.reduce_while(:ok, fn name, :ok ->
        case confined(dir, ["update-ref", "-d", name], write: :git) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  The one address the server pushes to for `remote`, which each command of
  a push is then given: `{:ok, address}` or `{:refused, reason}`
  (`Joseph.Workspaces.Git.Call.address/3`).
  """
  def push_address(dir, remote) do
    case Call.address(dir, remote, timeout: timeout(["remote"])) do
      :timeout -> {:refused, "git gave no answer about the remote's address"}
      result -> result
    end
  end

  @doc """
  Pushes the commit with the id `commit` to `branch` on `remote`, at the
  address `push_address/2` gave, and nothing else: no other branch and no tag. It is never forced, so a
  remote whose branch has commits that this one lacks refuses it, and it
  runs no hook of the repository's. The branch's name is checked as it
  was when the branch was made (`valid_branch?/1`). The answers are
  `fetch_or_refused/2`'s.
  """
  def push_or_refused(dir, remote, address, commit, branch) do
    pushed =
      if valid_branch?(branch),
        do: output_or_refused(dir, ["push", "--", remote, commit, branch], address: address),
        else: {:refused, "git does not take #{inspect(branch)} as a branch's name"}

    case pushed do
      {:ok, _output} ->
        :ok

      {:refused, reason} ->
        {:refused, reason}

      {:error, {:git, output}} ->
        reason = why_failed(output)
        Logger.warning("The server's git could not push in #{dir}, because #{reason}")
        {:failed, reason}
    end
  end

  @unreachable "the remote could not be reached, or did not answer in time"

  @doc """
  Whether a fetch, by what `fetch_or_refused/2` gave for it, failed because
  the remote could not be reached or did not answer in time.
  """
  def unreachable?(fetched), do: fetched == {:failed, @unreachable}

  # What git and SSH print, in the C locale `Call` runs them in, for each
  # kind of failure, in the order they are looked for: SSH says that a host
  # closed the connection after it refused a sign-in too.
  @failures [
    {~r/\[rejected\]|non-fast-forward|fetch first|stale info/i,
     "the remote's branch has commits that this one lacks, and the server never forces a push"},
    {~r/\[remote rejected\]|protected branch|pre-receive hook declined|GH0\d\d/i,
     "the remote did not take the branch, as a rule of its own may forbid"},
    {~r/src refspec .* does not match any/i, "the repository has no such branch"},
    {~r/Bad owner or permissions|Bad configuration option|terminating, \d+ bad config|Host key verification failed|HOST IDENTIFICATION HAS CHANGED|No matching host key|cannot run |command not found|UNPROTECTED PRIVATE KEY/i,
     "the server's own SSH setup did not allow it, such as its configuration files or its " <>
       "known hosts"},
    {~r/Permission denied \(|Authentication failed|could not read (Username|Password)|terminal prompts disabled|Too many authentication failures|returned error: 40[13]/i,
     "the remote did not accept the server's sign-in"},
    {~r/Protocol "http" .*disabled/i,
     "the remote sent the server on to an address without HTTPS, which it does not follow"},
    {~r/Could not resolve|Connection (refused|timed out|reset|closed)|Operation timed out|Network is unreachable|No route to host|Failed to connect|Could(n't| not) connect|unable to connect|gave no answer/i,
     @unreachable}
  ]

  # Lines the remote wrote are left out, though all it could do with one
  # is to have another of these sentences chosen.
  defp why_failed(output) do
    said = output |> String.split("\n") |> Enum.reject(&(&1 =~ ~r/\A\s*remote:/))

    Enum.find_value(@failures, "of a problem the server does not recognise", fn {pattern, reason} ->
      if Enum.any?(said, &(&1 =~ pattern)), do: reason
    end)
  end

  @doc "The address of `remote`, or `nil` when there is no such remote."
  def remote_url(dir, remote) do
    case output(dir, ["remote", "get-url", "--", remote]) do
      {:ok, url} -> line(url)
      _ -> nil
    end
  end

  @doc """
  The name of the default branch of `remote`, or `nil` when it cannot be
  found. The repository's own record of it (`refs/remotes/<remote>/HEAD`)
  is used when there is one, and the remote is asked otherwise, unless
  `ask: false` is given, as after a fetch that could not reach the remote: a
  host that is down would have to be waited for twice.

  With `record: false` the record is not read and the remote is always
  asked. The record is a ref, and a task that shares the repository can
  write refs, so a caller that acts for such a task asks the remote. With
  `address:` it is asked at that address (`push_address/2`).
  """
  def default_branch(dir, remote, opts \\ []) do
    prefix = "refs/remotes/#{remote}/"

    recorded =
      if Keyword.get(opts, :record, true),
        do: output(dir, ["symbolic-ref", "--quiet", prefix <> "HEAD"]),
        else: {:error, :not_read}

    with {:error, _} <- recorded,
         true <- Keyword.get(opts, :ask, true),
         {:ok, listing} <-
           output_or_refused(
             dir,
             ["ls-remote", "--symref", "--", remote, "HEAD"],
             Keyword.take(opts, [:address])
           ),
         [_, branch] <- Regex.run(~r{^ref: refs/heads/([^\t\n]+)\tHEAD$}m, listing) do
      branch
    else
      {:ok, ref} -> ref |> line() |> String.replace_prefix(prefix, "")
      _ -> nil
    end
  end

  @doc "The branch checked out in `dir`, or `nil` when `HEAD` is detached."
  def current_branch(dir) do
    case output(dir, ["symbolic-ref", "--quiet", "--short", "HEAD"]) do
      {:ok, name} -> line(name)
      _detached -> nil
    end
  end

  @doc """
  The files in `dir` with changes that are not committed, and the files
  git neither tracks nor ignores.
  """
  def uncommitted(dir) do
    with {:ok, status} <- output(dir, ["status", "--porcelain"]) do
      {:ok, status |> String.split("\n", trim: true) |> Enum.map(&porcelain_path/1)}
    end
  end

  @doc """
  How many commits `revs` have that `remote`'s `branch` lacks, as this
  machine last saw the remote (nothing is fetched). With no such remote
  branch, or no remote, it counts the commits that no remote has.

  Unlike `unsaved/2`, a commit counts even when another local branch has
  it: in a checkout that holds every task branch, one of them can contain
  a commit that is still missing from the remote's default branch.
  """
  def lacking(dir, revs, remote, branch) do
    upstream = remote && "refs/remotes/#{remote}/#{branch}"
    exclude = if upstream && ref_exists?(dir, upstream), do: [upstream], else: ["--remotes"]

    with {:ok, count} <- output(dir, ["rev-list", "--count" | revs] ++ ["--not" | exclude]) do
      {:ok, count |> String.trim() |> String.to_integer()}
    end
  end

  @doc "Whether `ref` names a commit in `dir`."
  def ref_exists?(dir, ref),
    do: run(dir, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"]) == :ok

  @doc """
  Moves the branch checked out in `dir` forward to `ref`. Git refuses
  when that is not a fast-forward, or when it would overwrite a change
  that is not committed.
  """
  def fast_forward(dir, ref), do: run(dir, ["merge", "--quiet", "--ff-only", ref])

  @doc """
  Removes the worktree at `path` and leaves its branch. Git refuses when
  the worktree has changes that are not committed or files it does not
  track, and nothing is removed then.

  When the directory has gone already, it is `forget_worktree/2`.
  """
  def remove_worktree(dir, path) do
    if File.dir?(path),
      do: run(dir, ["worktree", "remove", path]),
      else: forget_worktree(dir, path)
  end

  @doc """
  Removes git's record of the worktree at `path`, whose directory was seen
  to be gone. Nothing is removed when something is there again,
  `{:error, :there}`, or when the worktree is locked, `{:error, :locked}`.
  """
  def forget_worktree(dir, path) do
    with {:ok, worktrees} <- worktrees(dir) do
      worktree = Enum.find(worktrees, &(&1.path == Dirs.real(path)))

      # Looked at after the listing, as git deletes a worktree that is back.
      cond do
        File.lstat(path) != {:error, :enoent} -> {:error, :there}
        worktree == nil -> :ok
        worktree.locked -> {:error, :locked}
        true -> run(dir, ["worktree", "remove", path])
      end
    end
  end

  @doc """
  Whether git still has a worktree at `path` on its list for the
  repository in `dir`, which holds its branch: as after a prune when the
  worktree is locked (`git worktree lock`). `true` when the list cannot be
  read, since then nothing says the branch is free.
  """
  def worktree_registered?(dir, path) do
    case output(dir, ["worktree", "list", "--porcelain"]) do
      {:ok, listing} -> listed?(listing, path)
      {:error, _} -> true
    end
  end

  # Git lists each worktree by its path with every link followed.
  defp listed?(listing, path) do
    path = Dirs.real(path)

    listing
    |> String.split("\n")
    |> Enum.any?(&(&1 == "worktree " <> path))
  end

  @doc """
  Moves the worktree at `from` to `to`, which must not exist, with
  `git worktree move` run in `dir`, the repository it belongs to. Git
  refuses a locked worktree and one with submodules.
  """
  def move_worktree(dir, from, to), do: run(dir, ["worktree", "move", from, to])

  @doc """
  The worktrees on git's list for the repository in `dir`, the main one
  included, each as `%{path: path, branch: branch, prunable: boolean,
  locked: boolean}`, with `branch` `nil` for one on no branch. `{:error, {:git, output}}`
  when the list cannot be read.
  """
  def worktrees(dir) do
    with {:ok, listing} <- output(dir, ["worktree", "list", "--porcelain"]) do
      {:ok,
       listing
       |> String.split(~r/\n\n+/, trim: true)
       |> Enum.flat_map(fn block ->
         lines = String.split(block, "\n", trim: true)

         case lines do
           ["worktree " <> path | rest] ->
             [
               %{
                 path: path,
                 branch: Enum.find_value(rest, &branch_line/1),
                 prunable: Enum.any?(rest, &String.starts_with?(&1, "prunable")),
                 locked: Enum.any?(rest, &String.starts_with?(&1, "locked"))
               }
             ]

           _ ->
             []
         end
       end)}
    end
  end

  defp branch_line("branch refs/heads/" <> branch), do: branch
  defp branch_line(_line), do: nil
end
