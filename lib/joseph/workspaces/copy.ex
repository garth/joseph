defmodule Joseph.Workspaces.Copy do
  @moduledoc """
  A sandboxed task's own repository: a full repository in the task's
  folder, with git storage and settings of its own, in place of a
  worktree of the listed checkout. The task can write every file of it,
  so the server treats all of it as the task's words.

  One rule holds throughout: git never has a task's repository and the
  listed checkout in one view. Git runs on a task's repository only
  confined to that folder (`Joseph.Workspaces.Git.confined/3`), and git
  with the server's own reach, to fetch and to push, runs only in the
  listed checkout. Commits pass between the two in a folder of the
  server's own that each side sees in turn.

  These repositories are all under `root/0`, a folder that is the
  server's once it has claimed it (`claim/0`) and that holds nothing else.
  No worktree of a listed checkout is in it, and git with the server's own
  reach sees an empty folder in its place. A repository anywhere else is
  not one the server uses, pushes from or deletes (`placed?/1`).

    * `create/4` makes the repository, with the remote's branches and
      tags as the server last saw them and the task's branch checked out.
    * `refresh/2` brings it what the server has since learnt of the
      remote.
    * `snapshot/3` takes the task's branch as it stands to a ref of the
      server's own in the listed checkout and gives the commit's id,
      which is what the server pushes.
    * `record/4` then moves the listed checkout's own branch on to that
      commit, forward only.
    * `settled/3` says whether the repository can be deleted: only when it
      holds nothing but what the server gave it and the task's branch.
    * `delete/2` deletes it, with a last look at a moment when nothing can
      write to it.

  A task's repository holds nothing of the listed checkout but what the
  remote has, and the task's branch when the checkout already had one.
  The server keeps what it saw of the remote under names of its own
  (`Joseph.Workspaces.Git.Call.seen/1`), so a tag or a tracking ref that
  is only the checkout's is not taken for the remote's. Of what a task
  does in its repository, only the commits on its branch reach the listed
  checkout.
  """

  require Logger

  alias Joseph.Paths
  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.VerifiedFile
  alias Joseph.Workspaces.Git
  alias Joseph.Workspaces.Git.{Call, Dirs, Hosts}

  @start "refs/joseph/start"

  # The key in `preferences` under which the claimed folder is kept.
  @claim "workspaces.copies_root"

  @doc "The folder that holds every sandboxed task's repository, and nothing else."
  def root, do: Path.join(Paths.get(:workspaces), ".sandboxed")

  @doc """
  Makes `root/0` the server's own, which its database then says and
  nothing in the folder does. Only a folder that is not there or is empty
  can be claimed: one that holds anything, or is a link, is somebody
  else's, and the answer is `{:error, {:copies_root, root}}`.
  """
  def claim do
    root = root()

    :global.trans({{__MODULE__, :claim}, self()}, fn ->
      with false <- claimed?(),
           :ok <- made(root),
           {:ok, %File.Stat{type: :directory}} <- File.lstat(root),
           {:ok, []} <- :file.list_dir_all(root),
           :ok <- File.chmod(root, 0o700) do
        Repo.insert!(%Preference{key: @claim, value: root},
          on_conflict: {:replace, [:value, :updated_at]},
          conflict_target: :key
        )

        :ok
      else
        true -> :ok
        _taken -> {:error, {:copies_root, root}}
      end
    end)
  end

  defp made(root) do
    with :ok <- File.mkdir_p(Path.dirname(root)),
         {:error, :eexist} <- File.mkdir(root),
         do: :ok
  end

  @doc "Whether the server has made `root/0` its own (`claim/0`)."
  def claimed? do
    root = root()

    match?({:ok, %File.Stat{type: :directory}}, File.lstat(root)) and
      match?(%Preference{value: ^root}, Repo.get(Preference, @claim))
  end

  @doc "Whether `path` is where the server puts a task's repository: `<root>/<repo>/<name>`."
  def placed?(path), do: path |> Path.dirname() |> Path.dirname() == root() and claimed?()

  @doc """
  Makes the repository at `path` from the listed checkout at `source`,
  with `branch` checked out. The branch starts at the checkout's own
  branch of that name when it has one, or else at `base`, a ref of the
  checkout's. With neither it starts at the checkout's current commit,
  which only a checkout with no remote may do: with one, that commit can
  be work that was never published, so the answer is `{:error,
  :no_base}`.
  """
  def create(source, path, branch, base) do
    remote = Git.remote(source)

    start =
      cond do
        Git.branch_exists?(source, branch) -> "refs/heads/" <> branch
        is_binary(base) -> base
        remote == nil -> "HEAD"
        true -> nil
      end

    with true <- start != nil || {:error, :no_base},
         :ok <- File.mkdir(path) do
      # From here on the folder is this call's own to take away again.
      with {:ok, _} <- init(source, path),
           :ok <- name_remote(source, path, remote),
           :ok <- bring(source, path, remote, start),
           {:ok, _} <-
             Git.confined(
               path,
               ["checkout", "--quiet", "--no-track", "-B", branch, @start],
               write: :all
             ) do
        :ok
      else
        error ->
          delete(path)
          error
      end
    else
      {:error, :no_base} = error ->
        error

      {:error, reason} ->
        {:error, {:git, "the folder could not be made: #{inspect(reason)}"}}
    end
  end

  defp init(source, path) do
    format = Git.object_format(source)

    Git.confined(path, ["init", "--quiet", "--template=", "--object-format=" <> format],
      write: :all
    )
  end

  @doc """
  Brings the repository at `path` the remote's branches and tags as the
  server last saw them from the listed checkout at `source`. Nothing is
  fetched from the remote here: the caller does that first, in the listed
  checkout (`Joseph.Workspaces.Git.look/2`). A branch the remote no
  longer has goes from the task's repository too. A tag of the task's own
  stays, and one that the remote has under the same name is then left out.
  """
  def refresh(source, path) do
    case bring(source, path, Git.remote(source), nil) do
      :ok -> :ok
      {:error, {:git, output}} -> failed("bring the remote's branches to", path, output)
    end
  end

  @doc """
  Takes the commit `branch` points at in the task's repository at `path`
  into the listed checkout at `source`, and gives `{:ok, id}`. The id is
  fixed from then on, whatever the task does to its repository. A ref of
  the server's own, named after the repository and the id, holds it there
  for good (`refs/joseph/taken/<repository>/<id>`), so nothing taken once
  is lost by what is taken later. None of the checkout's branches move:
  `record/4` does that.

  The whole branch first goes into an empty repository of the server's
  own, which takes it only when nothing is missing. So every commit and
  file the id stands for came from the task's repository, and none is
  made up from what the listed checkout happens to hold. From there the
  listed checkout takes what it lacks, checking each object.

  A commit that the server has seen on the remote is not copied, as the
  listed checkout has it from there.
  """
  def snapshot(source, path, branch) do
    ref = "refs/heads/" <> branch

    with {:ok, id} <- tip(path, ref, :confined) do
      if tip(source, ref, :listed) == {:ok, id} or published?(source, id) do
        case Git.confined(source, ["update-ref", taken(path, id), id], write: :git) do
          {:ok, _} -> {:ok, id}
          {:error, {:git, output}} -> failed("keep the branch of", path, output)
        end
      else
        carry(source, path, ref, id)
      end
    else
      {:error, {:git, output}} -> failed("read the branch of", path, output)
    end
  end

  @doc """
  Moves `branch` in the listed checkout at `source` to the commit `id`
  that `snapshot/3` took from the repository at `path`, and makes it when
  the checkout has none. It only moves forward, in one step that git
  makes if nobody else moved the branch meanwhile. `:ok` as well when the
  branch has that commit already.

  `{:error, {:git, reason}}` when the branch has commits that the task's
  lacks, or is checked out: it then stays as it is, and the task's
  commits stay where `snapshot/3` put them.
  """
  def record(source, path, branch, id) do
    ref = "refs/heads/" <> branch
    taken = taken(path, id)

    if lacks(source, ref, taken) == 0 do
      :ok
    else
      args =
        ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules"] ++
          ["--", ".", "#{taken}:#{ref}"]

      case Git.confined(source, args, write: :git) do
        {:ok, _} ->
          :ok

        {:error, {:git, output}} ->
          # Git says nothing of the reason for a branch it leaves alone.
          parted = lacks(source, taken, ref) not in [0, nil]
          output = if(parted, do: to_string(output) <> " non-fast-forward", else: output)
          failed("move the listed checkout's branch for", path, output)
      end
    end
  end

  # How many of the commits of `there` the ref `here` lacks, or `nil` when
  # git could not count them, as with a ref that is not there.
  defp lacks(source, here, there) do
    with {:ok, count} <- Git.output(source, ["rev-list", "--count", there, "--not", here]),
         {number, _} <- Integer.parse(count) do
      number
    else
      _ -> nil
    end
  end

  @doc """
  Notes in the listed checkout that `remote` has `branch` at the commit
  `id`, after a push that put it there, so that the task's repository can
  learn it with no second look at the remote.
  """
  def seen(source, remote, branch, id) do
    args = ["update-ref", Call.seen(remote) <> "heads/" <> branch, id]
    with {:ok, _} <- Git.confined(source, args, write: :git), do: :ok
  end

  # The folder's name is the repository's alone, and is a branch's name
  # with no slash and an id, so it is a name git takes. The commit's id in
  # the name means that the ref never moves.

  @doc "The ref that holds the commit `id` in the listed checkout for good (`snapshot/3`)."
  def taken(path, id), do: "refs/joseph/taken/#{Path.basename(path)}/#{id}"

  @doc """
  The files in the task's repository at `path` with changes that are not
  committed, and the commits on `branch` that the server has not seen on
  the remote: what `Joseph.Workspaces.Git.unsaved/2` gives for a worktree.
  What the task's repository says of the remote does not count, since the
  task can write that. `remote?` says whether the listed checkout at
  `source` has a remote.
  """
  def unsaved(source, path, branch) do
    remote = Git.remote(source)

    with {:ok, uncommitted} <- uncommitted(path),
         {:ok, wanted, _places} <- wanted(source, remote),
         seen = wanted |> Map.values() |> Enum.uniq(),
         {:ok, number} <-
           count(path, ["--ignore-missing", "refs/heads/" <> branch, "--not" | seen]) do
      {:ok, %{uncommitted: uncommitted, unpushed: number, remote?: remote != nil}}
    end
  end

  @doc """
  The files in the task's repository with changes that are not committed,
  whatever its settings leave out of `git status`: every untracked file
  that a `.gitignore` does not name, a submodule with changes of any kind,
  and a file whose changes git was told not to look for
  (`git update-index --assume-unchanged` and `--skip-worktree`).
  """
  def uncommitted(path) do
    case changes(path) do
      {files, []} -> {:ok, files}
      {_files, [error | _]} -> error
    end
  end

  # Git is asked three times, and what one answer gave is kept when
  # another fails: the files, and the errors.
  defp changes(path) do
    asked = [
      {~w(status --porcelain --untracked-files=all --ignore-submodules=none),
       &String.slice(&1, 3..-1//1)},
      {~w(ls-files --others --exclude-per-directory=.gitignore), & &1},
      {~w(ls-files -v), &unseen/1}
    ]

    {files, errors} =
      Enum.reduce(asked, {[], []}, fn {args, file}, {files, errors} ->
        case Git.confined(path, args) do
          {:ok, output} ->
            {files ++ (output |> lines() |> Enum.map(file)), errors}

          {:error, {:git, output}} ->
            {files, errors ++ [failed("list the changed files in", path, output)]}
        end
      end)

    {files |> Enum.reject(&is_nil/1) |> Enum.uniq(), errors}
  end

  # An upper-case letter is a file git looks at, but for `S`.
  defp unseen(<<mark, " ", file::binary>>) when mark in ?a..?z or mark == ?S, do: file
  defp unseen(_line), do: nil

  defp lines(output), do: String.split(output, "\n", trim: true)

  @doc """
  Whether the task's repository at `path` can be deleted with nothing of
  the task's lost: `{:ok, id}`, with the commit its `branch` is at, or
  `{:kept, reason}`, which is all that `look/3` found.
  """
  def settled(source, path, branch) do
    case look(source, path, branch) do
      %{id: id, lost: [], unread: []} ->
        {:ok, id}

      %{lost: lost, unread: unread} ->
        {:kept, {:git, Enum.join(Enum.map(lost, &text/1) ++ unread, "; ")}}
    end
  end

  @doc """
  What would be lost if the task's repository at `path` was deleted:

    * `:lost`, a list of `{what, names}`: a short text, and each thing of
      that kind by its name, which can be none;
    * `:unread`, a list of texts, each saying what could not be read or
      is not named. With any in it, more could be lost than `:lost` has;
    * `:id`, the commit that `branch` is at once the listed checkout holds
      it, or `nil` when it does not.

  Each part is looked at whatever became of the others, so one that fails
  takes nothing else off the list.

  Nothing is lost when the repository matches this list and holds nothing
  else. Whatever is not on it is in `:lost`, and whatever cannot be read in
  `:unread`:

    * the task's branch is checked out, and its commit is in the listed
      checkout under a ref that stays (`snapshot/3`);
    * every other ref is one the server gave the repository, at the commit
      it gave it;
    * no commit, tag, file or folder is in git's storage that those refs do
      not lead to, such as a commit that was amended, or a file that was
      staged and then changed or taken back;
    * no file is changed or untracked, and no submodule is filled;
    * every file in its git folder, however deep, is one that git or an
      agent's program is known to make, and holds what such a file holds.
      So there is no merge or rebase half done, no other worktree, no hook,
      no message of a commit that was never made, and no setting that
      could hide a change;
    * there is no folder in it that the server cannot open.

  Files that a `.gitignore` names go with the repository, as with a
  worktree, and are not looked for.
  """
  def look(source, path, branch) do
    {_hash, _newest, closed} = walk(path)
    snapshot = snapshot(source, path, branch)
    id = with {:ok, id} <- snapshot, do: id, else: (_error -> nil)
    {files, unread} = changes(path)
    held = Git.refs(path, [], :confined)

    checked_out =
      if current_branch(path) == branch,
        do: :ok,
        else: {:lost, {"the task's branch is not the one checked out", []}}

    found =
      List.flatten([
        unopened(closed),
        lost("changes that are not committed", files),
        no_submodule(path),
        checked_out,
        unread,
        refs(path, branch, snapshot, id, held),
        usual(path, Git.remote(source), held)
      ])

    %{
      id: id,
      lost: for({:lost, lost} <- found, uniq: true, do: lost),
      unread: for({:error, {:git, output}} <- found, uniq: true, do: to_string(output))
    }
  end

  # More names than anyone reads, and than a page should hold.
  @listed 1000

  # Names a task chose, each on one line. When there are more than the list
  # takes, that is something the list does not say.
  defp lost(_what, []), do: :ok

  defp lost(what, names) do
    names = names |> Enum.map(&printable/1) |> Enum.uniq() |> Enum.sort()
    {listed, more} = Enum.split(names, @listed)

    [{:lost, {what, listed}}] ++
      if more == [],
        do: [],
        else: [{:error, {:git, "#{length(more)} more than are listed of: #{what}"}}]
  end

  # Every ref the server did not give, whether or not the branch could be
  # taken: with no `id` the task's branch is one of them. Without the
  # server's record, that is every ref there is.
  defp refs(path, branch, snapshot, id, held) do
    {given, record} =
      case given(path) do
        {:ok, given} -> {given, :ok}
        error -> {MapSet.new(), error}
      end

    case held do
      {:ok, held} ->
        taken =
          cond do
            id != nil -> :ok
            Map.has_key?(held, "refs/heads/" <> branch) -> snapshot
            true -> {:lost, {"the task's branch is not in it any more", []}}
          end

        [taken, record, other_refs(held, branch, id, given), nothing_loose(path, held, given)]

      {:error, {:git, output}} ->
        [record, failed("list the branches, tags and stashes of", path, output)]
    end
  end

  defp unopened([]), do: :ok

  defp unopened(closed),
    do: {:error, {:git, "files or folders that the server cannot open: #{some(closed)}"}}

  # The system's clock for files can be this far behind, in milliseconds.
  @clock_lag 20

  @doc """
  A digest of the folder at `path` as it stands: of every file, link and
  folder in it, git's and ignored ones included, with its size and the
  times the system keeps. It does not read the files, since the system
  sets a file's change time whatever is done to it.

  They are read in whole seconds, so a change in the second just gone
  could be followed by another that leaves the same time. The digest is
  then taken again once that second is over. For a folder that still
  changes after that it is one that no other digest equals.
  """
  def state(path), do: state(path, 2)

  defp state(path, tries) do
    {hash, newest, _closed} = walk(path)
    wait = (newest + 1) * 1000 + @clock_lag - System.os_time(:millisecond)

    cond do
      # A time further ahead is from a clock that was wrong.
      wait not in 1..(1000 + @clock_lag)//1 ->
        :crypto.hash_final(hash)

      tries == 0 ->
        :crypto.strong_rand_bytes(32)

      true ->
        Process.sleep(wait)
        state(path, tries - 1)
    end
  end

  # The folder's hash so far, the newest change time in it, and what in it
  # could not be opened, by its path in the folder.
  defp walk(path), do: walk(path, ".", {:crypto.hash_init(:sha256), 0, []})

  defp walk(root, name, {hash, newest, closed}) do
    path = Path.join(root, name)

    case File.lstat(path, time: :posix) do
      {:ok, stat} ->
        # Moving the folder sets its own times and mode and nothing else's.
        stat = if name == ".", do: %{stat | mtime: 0, ctime: 0, mode: 0}, else: stat
        seen = {name, stat.type, stat.size, stat.mode, stat.inode, stat.mtime, stat.ctime}
        found = {add(hash, seen), max(newest, stat.ctime), closed}
        if stat.type == :directory, do: inside(root, name, found), else: found

      {:error, reason} ->
        {add(hash, {name, reason}), newest, closed(reason, name, closed)}
    end
  end

  # `list_dir_all` also gives the names that are not text.
  defp inside(root, name, {hash, newest, closed} = found) do
    case :file.list_dir_all(Path.join(root, name)) do
      {:ok, names} ->
        names
        |> Enum.map(&raw/1)
        |> Enum.sort()
        |> Enum.reduce(found, &walk(root, if(name == ".", do: &1, else: name <> "/" <> &1), &2))

      {:error, reason} ->
        {hash, newest, closed(reason, name, closed)}
    end
  end

  defp add(hash, term), do: :crypto.hash_update(hash, :erlang.term_to_binary(term))

  defp closed(:enoent, _name, closed), do: closed
  defp closed(_reason, name, closed), do: [name | closed]

  defp raw(name) when is_binary(name), do: name

  defp raw(name),
    do: :unicode.characters_to_binary(name, :unicode, :file.native_name_encoding())

  # What git, and an agent's program, keep in a git folder. Files that git
  # reads itself, where one that is not what it should be is an error:
  @read_by_git ~w(HEAD index)
  # its storage, where a file with one of these names holds objects that
  # `nothing_loose/3` asks for, or an index of them:
  @objects ~r"\Aobjects/(?:[0-9a-f]{2}/(?:[0-9a-f]{38}|[0-9a-f]{62})|pack/pack-[0-9a-f]+\.(?:pack|idx|rev|bitmap|mtimes)|pack/multi-pack-index(?:-[0-9a-f]+\.(?:bitmap|rev))?|info/commit-graph|info/commit-graphs/(?:commit-graph-chain|graph-[0-9a-f]+\.graph))\z"
  # and files of a few words, by what each of their lines is.
  @id "(?:[0-9a-f]{40}|[0-9a-f]{64})"
  @lines [
    {~r"\A(?:ORIG_HEAD|refs/.+)\z"s, ~r"\A#{@id}\z"},
    {~r"\Apacked-refs\z", ~r"\A(?:# pack-refs with:[a-z -]*|\^#{@id}|#{@id} refs/\S+)\z"},
    {~r"\AFETCH_HEAD\z", ~r"\A#{@id}\t(?:not-for-merge)?\t.*\z"},
    {~r"\Alogs/(?:HEAD|refs/.+)\z"s, ~r"\A#{@id} #{@id} .*> \d+ [+-]\d{4}(?:\t.*)?\z"},
    {~r"\Ainfo/refs\z", ~r"\A#{@id}\trefs/\S+\z"},
    {~r"\Aobjects/info/packs\z", ~r"\A(?:P pack-[0-9a-f]+\.pack)?\z"},
    # Patterns of files to ignore, with no words between them.
    {~r"\Ainfo/exclude\z", ~r"\A(?:[^#\s]\S*)?\z"},
    # The name OpenCode gives the project.
    {~r"\Aopencode\z", ~r"\A[A-Za-z0-9_-]{1,64}\z"}
  ]
  # A file of lines larger than this is not read.
  @largest 16 * 1024 * 1024

  # With the value too, since `core.fileMode=false` hides a change.
  @settings ~w(core.repositoryformatversion=0 core.repositoryformatversion=1 core.filemode=true
               core.bare=false core.logallrefupdates=true)
  # The folder of hooks is one that a project's own setup names. What is in
  # it is looked at like any other file.
  @any_value ~w(extensions.objectformat user.name user.email core.hookspath)
  @per_branch ~w(remote merge rebase pushremote)

  defp usual(path, remote, held) do
    case File.lstat(Path.join(path, ".git")) do
      {:ok, %File.Stat{type: :directory}} ->
        files = git_files(Path.join(path, ".git"), nil)
        names = MapSet.new(files, &elem(&1, 0))
        held = with {:ok, held} <- held, do: held, else: (_error -> %{})

        more =
          for {name, type} <- files,
              type != :regular or not known?(path, name, names, held),
              do: name

        [
          lost("files in its git folder that a new one does not have", more),
          usual_settings(path, remote)
        ]

      _other ->
        {:error, {:git, "its git folder is not one the server made"}}
    end
  end

  # Every file, link and the like in the git folder, by its name there. A
  # folder with nothing in it holds nothing, and one that does not open is
  # found by `walk/1`.
  defp git_files(folder, name) do
    case :file.list_dir_all(if(name, do: Path.join(folder, name), else: folder)) do
      {:ok, names} ->
        Enum.flat_map(names, fn entry ->
          name = if(name, do: name <> "/" <> raw(entry), else: raw(entry))

          case File.lstat(Path.join(folder, name)) do
            {:ok, %File.Stat{type: :directory}} -> git_files(folder, name)
            {:ok, %File.Stat{type: type}} -> [{name, type}]
            {:error, _reason} -> []
          end
        end)

      {:error, _reason} ->
        []
    end
  end

  # Whether the server knows what the file is for and it holds no more than
  # that. What git leaves unread is not known: a ref it passes over, or a
  # pack without its index.
  defp known?(path, name, names, held) do
    cond do
      name in @read_by_git -> true
      name == "config" -> with {:ok, text} <- git_file(path, name), do: not (text =~ ~r/[#;]/)
      name == "COMMIT_EDITMSG" -> said?(path, git_file(path, name))
      name =~ @objects -> not String.ends_with?(name, ".pack") or index(name) in names
      String.starts_with?(name, "refs/") and not Map.has_key?(held, name) -> false
      true -> lines?(git_file(path, name), Enum.find(@lines, fn {file, _} -> name =~ file end))
    end == true
  end

  defp index(pack), do: String.replace_suffix(pack, ".pack", ".idx")

  defp lines?({:ok, text}, {_file, line}), do: text |> lines() |> Enum.all?(&(&1 =~ line))
  defp lines?(_unread_or_unknown, _line), do: false

  # The message file is the last commit's, and a commit that git refused or
  # the task gave up leaves one that no commit has.
  defp said?(path, {:ok, text}) do
    args = ["rev-list", "--max-count=1000", "--format=%B%x00", "HEAD"]

    with false <- words(text) == [],
         {:ok, said} <- Git.confined(path, args) do
      said
      |> String.split(<<0>>)
      |> Enum.any?(fn commit ->
        words(text) ==
          commit |> String.trim_leading() |> String.replace(~r/\A.*\n/, "") |> words()
      end)
    else
      true -> true
      _error -> false
    end
  end

  defp said?(_path, _unread), do: false

  # A message without the lines git adds to it for the editor.
  defp words(text) do
    text
    |> String.split(~r/^# -+ >8 -+$/m, parts: 2)
    |> hd()
    |> String.split("\n")
    |> Enum.reject(&(&1 =~ ~r/^#(?:[ \t]|$)/))
    |> Enum.flat_map(&String.split/1)
  end

  # Links are not followed, in any part of the name.
  defp git_file(path, name) do
    VerifiedFile.read_whole(path, [".git" | String.split(name, "/")], @largest,
      open_timeout: 10_000,
      timeout: 30_000
    )
  end

  defp usual_settings(path, remote) do
    with {:ok, bare} <- Git.confined(path, ["rev-parse", "--is-bare-repository"]),
         "false\n" <- bare,
         {:ok, settings} <- Git.confined(path, ["config", "--local", "--list", "-z"]),
         [] <- settings |> String.split(<<0>>, trim: true) |> Enum.flat_map(&unusual(&1, remote)) do
      :ok
    else
      [_ | _] = names -> lost("settings of its own", names)
      {:error, {:git, output}} -> failed("read the settings of", path, output)
      _bare -> {:error, {:git, "its git folder is not one the server made"}}
    end
  end

  # A setting's name when it is not one of the usual, and never its value.
  defp unusual(setting, remote) do
    [name | value] = String.split(setting, "\n", parts: 2)

    usual? =
      case name do
        "remote." <> rest -> of_remote?(rest, value, remote)
        "branch." <> rest -> rest |> String.split(".") |> List.last() |> Kernel.in(@per_branch)
        _ -> name in @any_value or Enum.join([name | value], "=") in @settings
      end

    if usual?, do: [], else: [name]
  end

  # What the server wrote of the remote, whose address may have been
  # another then, and what `gh` notes of it.
  defp of_remote?(setting, [value], remote) when is_binary(remote) do
    cond do
      setting == remote <> ".url" -> Hosts.plain(value) != nil
      setting == remote <> ".fetch" -> value == "+refs/heads/*:refs/remotes/#{remote}/*"
      true -> setting == remote <> ".gh-resolved" and value == "base"
    end
  end

  defp of_remote?(_setting, _value, _remote), do: false

  # A submodule's folder is empty until it is filled, and then it is a
  # repository of its own, which nothing here looks into.
  defp no_submodule(path) do
    with {:ok, listing} <- Git.confined(path, ["ls-files", "--stage", "-z"]) do
      filled =
        for "160000 " <> rest <- String.split(listing, <<0>>, trim: true),
            [_, name] <- [String.split(rest, "\t", parts: 2)],
            not unfilled?(path, String.split(name, "/")),
            do: name

      lost("submodules", filled)
    else
      {:error, {:git, output}} -> failed("list the submodules of", path, output)
    end
  end

  # Whether the folder is empty or not there. A link on the way to it is
  # neither, and is not followed.
  defp unfilled?(path, []), do: :file.list_dir_all(path) == {:ok, []}

  defp unfilled?(path, [name | rest]) do
    path = Path.join(path, name)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> unfilled?(path, rest)
      other -> other == {:error, :enoent}
    end
  end

  defp other_refs(held, branch, id, given) do
    names =
      for {name, at} = ref <- held,
          {name, at} != {"refs/heads/" <> branch, id},
          given_line(ref) not in given,
          do: name

    lost("branches, tags or stashes of its own", names)
  end

  # Commits that a ref given earlier led to are the remote's, though the
  # ref has since moved on.
  defp nothing_loose(path, held, given) do
    ids = given |> Enum.map(&(&1 |> String.split(" ") |> hd())) |> Enum.uniq()

    # Git takes no ids at all for a mistake.
    known =
      if ids == [],
        do: {:ok, ""},
        else: Git.confined(path, ["rev-list", "--ignore-missing", "--no-walk=unsorted" | ids])

    with {:ok, known} <- known,
         {:ok, found} <-
           Git.confined(
             path,
             ~w(fsck --connectivity-only --no-reflogs --no-progress) ++
               Enum.uniq(Map.values(held) ++ lines(known))
           ) do
      # Git names those that no other leads to.
      loose = for "dangling " <> object <- lines(found), do: object
      kept = Enum.uniq(Map.values(held) ++ lines(known))

      lost(
        "work that is on no branch, such as an amended commit or a file that was staged and " <>
          "then changed (git cat-file -p shows each)",
        commits(path, loose, kept) ++
          for(object <- loose, not String.starts_with?(object, "commit "), do: kind(object))
      )
    else
      {:error, {:git, output}} -> failed("look for work on no branch in", path, output)
    end
  end

  # The loose commits, and those that only they lead to, each as `commit
  # <id>` with the first line of its message. When git cannot say, the ones
  # it named stand in the list without that.
  defp commits(path, loose, kept) do
    ids = for "commit " <> id <- loose, do: id
    args = ["rev-list", "--format=%s", "--max-count=#{@listed + 1}"]

    with [_ | _] <- ids,
         {:ok, output} <- Git.confined(path, args ++ ids ++ ["--not" | kept]) do
      for ["commit " <> id, title] <- output |> String.split("\n") |> Enum.chunk_every(2),
          do: String.trim_trailing("commit #{id} #{title}")
    else
      _none -> for id <- ids, do: "commit " <> id
    end
  end

  # Git's words for a file and a folder are blob and tree.
  defp kind("blob " <> id), do: "file " <> id
  defp kind("tree " <> id), do: "folder " <> id
  defp kind(tag), do: tag

  defp some(names), do: names |> Enum.map(&printable/1) |> Enum.sort() |> Enum.join(", ")

  @doc "One of the `lost` of `look/3` in a few words, with three names at most."
  def text({what, []}), do: what

  def text({what, names}) do
    shown = names |> Enum.take(3) |> Enum.map_join(", ", &String.slice(&1, 0, 100))
    more = if length(names) > 3, do: " and #{length(names) - 3} more", else: ""
    "#{what}: #{shown}#{more}"
  end

  defp printable(name),
    do: name |> String.replace_invalid("?") |> String.replace(~r/[[:cntrl:]]/u, "?")

  @doc "Deletes the task's repository at `path`, with the server's record of it."
  def delete(path) do
    all_writable(path)

    with {:ok, _} = done <- File.rm_rf(path) do
      with {:error, reason} when reason != :enoent <- File.rm(path <> ".given") do
        Logger.warning("The server could not delete #{path}.given: #{reason}")
      end

      done
    end
  end

  # Nothing can be deleted from a folder that is read-only, as some tools
  # leave theirs. Only folders are changed, and no link is followed.
  defp all_writable(path) do
    with :ok <- writable(path), {:ok, names} <- :file.list_dir_all(path) do
      Enum.each(names, &all_writable(Path.join(path, raw(&1))))
    end
  end

  defp writable(path) do
    with {:ok, %File.Stat{type: :directory, mode: mode}} <- File.lstat(path),
         do: File.chmod(path, Bitwise.bor(mode, 0o700))
  end

  @doc """
  Deletes the task's repository at `path` once `check`, given the folder
  it is in, answers `{:ok, _}`: `:ok`, the answer of `check` when that is
  another, or `{:kept, reason}`. The reason is `{:partly_removed, posix}`
  when the deletion failed after it had begun, so that files may be gone.

  `check` runs twice. After the first yes the server moves the repository
  to a folder of its own that nobody else knows, makes sure that no
  program has it open (`open?/1`), and asks again there. So what is
  deleted is what was checked, as nothing can write to it in between. It
  goes back to `path` when it is not deleted.
  """
  def delete(path, check) do
    with {:ok, _} <- quiet(path, check),
         :ok <- move_aside(path) do
      try do
        with {:ok, _} <- quiet(aside(path), check),
             {:ok, _} <- delete(aside(path)) do
          :ok
        else
          {:error, reason, _file} -> {:kept, {:partly_removed, reason}}
          other -> other
        end
      after
        put_back(path)
      end
    end
  end

  defp quiet(path, check) do
    if open?(path),
      do: {:kept, {:git, "a program on this machine still has its folder open"}},
      else: check.(path)
  end

  # Under the folder of all of them, so that git does not see it there
  # either, and with the same name, which is in the refs of `taken/2`.
  defp aside(path) do
    [repo, name] = path |> Path.split() |> Enum.take(-2)
    Path.join([root(), ".removing", repo, name])
  end

  defp move_aside(path) do
    aside = aside(path)
    # A folder that is read-only itself cannot be moved.
    writable(path)

    # The record goes first and comes back last, so wherever the server
    # stops, `put_back/1` finds the rest.
    with :ok <- File.mkdir_p(Path.dirname(aside)),
         moved when moved in [:ok, {:error, :enoent}] <-
           File.rename(path <> ".given", aside <> ".given"),
         :ok <- File.rename(path, aside) do
      :ok
    else
      {:error, reason} ->
        put_back(path)
        {:kept, {:git, "its folder could not be moved: #{reason}"}}
    end
  end

  @doc """
  Puts a repository back at `path` that the server had moved aside to
  delete (`delete/2`), as after a stop in the middle of that. It does
  nothing when there is none, or when something is at `path`. The answer
  is an error when there was one and it could not be put back, or when the
  server cannot tell whether there is one.
  """
  def put_back(path) do
    for end_of <- ["", ".given"],
        File.lstat(path <> end_of) == {:error, :enoent},
        {:error, reason} <- [restore(aside(path) <> end_of, path <> end_of)],
        reduce: :ok,
        do: (_ -> {:error, {:git, "its folder could not be put back: #{reason}"}})
  end

  defp restore(aside, path) do
    case File.lstat(aside) do
      {:ok, _} ->
        File.mkdir_p(Path.dirname(path))
        File.rename(aside, path)

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether a program on this machine has the folder at `path` open: a
  sandbox that has it mounted, whatever runs in that, or a program that
  works in it or has a file in it open. `true` when the server cannot
  tell, for want of a `/proc`. A program of another user, whose files the
  server cannot see, counts only when it has the folder mounted.
  """
  def open?(path) do
    path = Dirs.real(path)

    case File.ls("/proc") do
      {:ok, names} ->
        Enum.any?(names, &(&1 =~ ~r/\A\d+\z/ and holds?("/proc/" <> &1, path)))

      {:error, _reason} ->
        true
    end
  end

  defp holds?(process, path) do
    mounted?(process, path) or
      Enum.any?([process <> "/cwd" | descriptors(process <> "/fd")], fn link ->
        case :file.read_link_all(link) do
          {:ok, target} -> inside?(raw(target), path)
          {:error, _reason} -> false
        end
      end)
  end

  defp descriptors(folder) do
    case File.ls(folder) do
      {:ok, names} -> Enum.map(names, &Path.join(folder, &1))
      {:error, _reason} -> []
    end
  end

  # The fourth field of a line is the folder that is mounted, by its place
  # on its own disk, so only the end of the path is known to be in it.
  defp mounted?(process, path) do
    place = "/" <> (path |> Path.split() |> Enum.take(-3) |> Path.join())

    place =
      Regex.replace(~r/[ \t\n\\]/, place, fn <<char>> ->
        "\\" <> String.pad_leading(Integer.to_string(char, 8), 3, "0")
      end)

    case File.read(process <> "/mountinfo") do
      {:ok, mounts} ->
        mounts
        |> lines()
        |> Enum.any?(fn mount ->
          folder = mount |> String.split(" ") |> Enum.at(3, "")
          String.contains?(folder <> "/", place <> "/")
        end)

      {:error, _reason} ->
        false
    end
  end

  defp inside?(target, path), do: target == path or String.starts_with?(target, path <> "/")

  defp count(path, revs) do
    with {:ok, count} <- Git.confined(path, ["rev-list", "--count" | revs]),
         {number, ""} <- Integer.parse(Git.line(count)) do
      {:ok, number}
    else
      {:error, {:git, output}} -> failed("read", path, output)
      _other -> failed("read", path, "the count of commits was not a number")
    end
  end

  @doc "The branch checked out in the task's repository, or `nil` for none."
  def current_branch(path) do
    case Git.confined(path, ["rev-parse", "--symbolic-full-name", "HEAD"]) do
      {:ok, "refs/heads/" <> branch} -> Git.line(branch)
      _other -> nil
    end
  end

  # The task cannot reach the remote, so its address is there to read and
  # no more. One of any but the plain forms could hold a sign-in, and the
  # task's repository goes without it.
  defp name_remote(_source, _path, nil), do: :ok

  defp name_remote(source, path, remote) do
    case Hosts.plain(Git.remote_url(source, remote)) do
      nil ->
        :ok

      url ->
        with {:ok, _} <- Git.confined(path, ["remote", "add", "--", remote, url], write: :all),
             do: :ok
    end
  end

  # Brings the task's repository the remote's branches and tags, as the
  # server last saw them, and with `start` the commit the task's branch
  # begins at. The file that carries them holds only what the task's
  # repository says it lacks. A ref that moved to a commit the repository
  # already has cannot travel in that file, so it is set afterwards, and a
  # branch that the remote dropped is taken away.
  defp bring(source, path, remote, start) do
    with {:ok, wanted, places} <- wanted(source, remote),
         {:ok, held} <- held(path, remote),
         {:ok, given} <- given(path),
         wanted = Map.drop(wanted, own_tags(held, given)),
         :ok <- give(source, path, wanted, given, start) do
      if start == nil and wanted == held do
        :ok
      else
        lacking = held |> Map.values() |> Enum.uniq()

        names =
          for({name, _id} <- wanted, do: place(name, places)) ++ List.wrap(start)

        refspecs =
          if(start, do: ["+#{start}:#{@start}"], else: []) ++
            for {there, here} <- places, do: "+#{there}*:#{here}*"

        # What went goes first: there cannot be `a/b` while there is `a`.
        with :ok <- drop(path, remote, wanted, held),
             :ok <- carried(source, path, names, lacking, refspecs),
             {:ok, held} <- held(path, remote) do
          update_refs(path, for({name, id} <- wanted, held[name] != id, do: [name, id]))
        end
      end
    end
  end

  # The server's own record of each ref it ever gave the task's repository
  # and the commit it was at, one to a line, in a file beside the
  # repository that the task cannot see. It is written before the refs are
  # given, and nothing is taken out of it. So a ref it does not hold is of
  # the task's making, and a record that was lost or cut short only makes
  # the server keep more.
  defp given(path) do
    case File.read(path <> ".given") do
      {:ok, text} -> {:ok, MapSet.new(String.split(text, "\n", trim: true))}
      {:error, :enoent} -> {:ok, MapSet.new()}
      {:error, reason} -> {:error, {:git, "its record could not be read: #{inspect(reason)}"}}
    end
  end

  defp give(source, path, wanted, given, start) do
    with {:ok, wanted} <- with_start(source, wanted, start) do
      case for ref <- wanted, line = given_line(ref), line not in given, do: [line, "\n"] do
        [] ->
          :ok

        lines ->
          with {:error, reason} <- File.write(path <> ".given", lines, [:append]),
               do: {:error, {:git, "its record could not be written: #{inspect(reason)}"}}
      end
    end
  end

  defp with_start(_source, wanted, nil), do: {:ok, wanted}

  defp with_start(source, wanted, start) do
    with {:ok, id} <- tip(source, start, :listed), do: {:ok, Map.put(wanted, @start, id)}
  end

  defp given_line({name, id}), do: id <> " " <> name

  defp own_tags(held, given) do
    for {"refs/tags/" <> _ = name, _id} = ref <- held, given_line(ref) not in given, do: name
  end

  defp carried(_source, _path, [], _lacking, _refspecs), do: :ok

  defp carried(source, path, names, lacking, refspecs) do
    Git.with_folder(fn folder ->
      case Git.bundle(source, folder, names ++ ["--not" | lacking], :listed) do
        :ok -> Git.take(path, folder, refspecs, :all)
        :empty -> :ok
        error -> error
      end
    end)
  end

  # What the task's repository is to have of the remote, by the names it
  # has there, and where the listed checkout keeps it: what the server saw
  # when it last looked, which can be nothing. A remote it has not looked
  # at yet is an error. What an ordinary fetch left in the checkout says
  # nothing here, since anyone can write that.
  defp wanted(_source, nil), do: {:ok, %{}, []}

  defp wanted(source, remote) do
    seen = Call.seen(remote)
    places = [{seen <> "heads/", "refs/remotes/#{remote}/"}, {seen <> "tags/", "refs/tags/"}]

    with true <- Git.observed?(source, remote),
         {:ok, found} <- Git.refs(source, [seen]) do
      {:ok, Map.new(found, fn {name, id} -> {moved(name, places), id} end), places}
    else
      false -> {:error, {:git, "the server has not seen what the remote has yet"}}
      error -> error
    end
  end

  # A ref's name in the task's repository, from the listed checkout's, and
  # the other way round.
  defp moved(name, places) do
    Enum.find_value(places, name, fn {there, here} ->
      if String.starts_with?(name, there), do: String.replace_prefix(name, there, here)
    end)
  end

  defp place(name, places), do: moved(name, for({there, here} <- places, do: {here, there}))

  defp held(path, nil), do: Git.refs(path, ["refs/tags"], :confined)

  defp held(path, remote),
    do: Git.refs(path, ["refs/remotes/#{remote}/", "refs/tags"], :confined)

  defp drop(_path, nil, _wanted, _held), do: :ok

  defp drop(path, remote, wanted, held) do
    gone =
      for {name, _id} <- held,
          String.starts_with?(name, "refs/remotes/#{remote}/"),
          not Map.has_key?(wanted, name),
          do: ["-d", name]

    update_refs(path, gone)
  end

  defp update_refs(path, updates) do
    Enum.reduce_while(updates, :ok, fn args, :ok ->
      case Git.confined(path, ["update-ref" | args], write: :all) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp tip(dir, ref, how) do
    args = ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"]

    read =
      if how == :confined, do: Git.confined(dir, args), else: Git.output(dir, args)

    with {:ok, output} <- read do
      id = Git.line(output)
      if Git.id?(id), do: {:ok, id}, else: {:error, {:git, "no commit's id came back"}}
    end
  end

  # Whether the server has seen the commit on the remote, so
  # that there is nothing of the task's to copy.
  defp published?(source, id) do
    with remote when is_binary(remote) <- Git.remote(source),
         true <- Git.observed?(source, remote),
         args = ["rev-list", "--count", id, "--not", "--glob=" <> Call.seen(remote) <> "*"],
         {:ok, count} <- Git.output(source, args) do
      Git.line(count) == "0"
    else
      _ -> false
    end
  end

  # Git carries a ref and not an id, so it reads the branch again. When that
  # gives another commit, nothing is taken.
  defp carry(source, path, ref, id) do
    Git.with_folder(fn whole ->
      Git.with_folder(fn apart ->
        with :ok <- Git.bundle(path, whole, [ref]),
             {:ok, held} <- Git.empty(apart, Git.object_format(source)),
             :ok <- Git.take(held, whole, ["#{ref}:#{ref}"], :all),
             {:ok, ^id} <- tip(held, ref, :confined) do
          taken = taken(path, id)

          with :ok <- Git.take(source, apart, ["+#{ref}:#{taken}"], :git),
               {:ok, ^id} <- tip(source, taken, :listed) do
            {:ok, id}
          else
            {:error, {:git, output}} ->
              failed("take the branch into the listed checkout from", path, output)

            _other ->
              failed(
                "take the branch into the listed checkout from",
                path,
                "the commit did not arrive"
              )
          end
        else
          {:ok, _other} -> failed("copy the branch of", path, "the branch moved meanwhile")
          :empty -> failed("copy the branch of", path, "it has no such branch")
          {:error, {:git, output}} -> failed("copy the branch of", path, output)
        end
      end)
    end)
  end

  # What git said can hold the task's own words, so the caller gets a
  # sentence of the server's and the log gets no more than that.
  defp failed(what, path, output) do
    output = to_string(output)

    why =
      cond do
        output =~ "refusing to fetch into branch" ->
          "the branch is checked out in the listed checkout or in a worktree of it"

        output =~ "non-fast-forward" ->
          "the listed checkout's branch of that name has commits that the task's lacks"

        output =~ "the branch moved meanwhile" ->
          "the branch got another commit while the server took it"

        output =~ "more refs than the server reads" ->
          "it has more of them than the server reads"

        true ->
          "git did not accept it"
      end

    Logger.warning("The server's git could not #{what} the task's repository at #{path}: #{why}")
    {:error, {:git, "the server could not #{what} the task's own repository: #{why}"}}
  end
end
