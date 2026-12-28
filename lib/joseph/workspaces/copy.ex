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
  alias Joseph.Workspaces.Git
  alias Joseph.Workspaces.Git.{Call, Hosts}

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
           {:ok, []} <- File.ls(root),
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
        carry(source, path, ref)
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
          {:ok, output} -> {files ++ (output |> lines() |> Enum.map(file)), errors}
          {:error, {:git, output}} -> {files, errors ++ [failed("read", path, output)]}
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
      %{id: id, lost: []} -> {:ok, id}
      %{lost: lost} -> {:kept, {:git, Enum.join(lost, "; ")}}
    end
  end

  @doc """
  What would be lost if the task's repository at `path` was deleted:

    * `:lost`, a list of short texts;
    * `:unread`, whether something could not be read, so that more could
      be lost than `:lost` names. It then says what that was;
    * `:id`, the commit that `branch` is at once the listed checkout holds
      it, or `nil` when it does not.

  Each part is looked at whatever became of the others, so one that fails
  takes nothing else off the list.

  Nothing is lost when the repository matches this list and holds nothing
  else. Whatever is not on it, and whatever cannot be read, is in `:lost`:

    * the task's branch is checked out, and its commit is in the listed
      checkout under a ref that stays (`snapshot/3`);
    * every other ref is one the server gave the repository, at the commit
      it gave it;
    * no commit or tag is in it that those refs do not lead to, such as
      one that was amended;
    * no file is changed or untracked, and no submodule is filled;
    * its git folder has only the files that git makes in any repository.
      So there is no merge or rebase half done, no other worktree, no hook,
      and no setting that could hide a change;
    * there is no folder in it that the server cannot open.

  Files that a `.gitignore` names go with the repository, as with a
  worktree, and are not looked for.
  """
  def look(source, path, branch) do
    {_hash, _newest, closed} = walk(path)
    snapshot = snapshot(source, path, branch)
    id = with {:ok, id} <- snapshot, do: id, else: (_error -> nil)
    {files, unread} = changes(path)

    files =
      if files == [],
        do: :ok,
        else: {:lost, "changes that are not committed: #{some(files)}"}

    checked_out =
      if current_branch(path) == branch,
        do: :ok,
        else: {:lost, "the task's branch is not the one checked out"}

    found =
      [unopened(closed), files, no_submodule(path), checked_out | unread] ++
        refs(path, branch, snapshot, id) ++ usual(path)

    lost =
      Enum.flat_map(found, fn
        :ok -> []
        {:lost, what} -> [what]
        {:error, {:git, output}} -> [to_string(output)]
      end)

    %{id: id, lost: Enum.uniq(lost), unread: Enum.any?(found, &match?({:error, _}, &1))}
  end

  # Every ref the server did not give, whether or not the branch could be
  # taken: with no `id` the task's branch is one of them. Without the
  # server's record, that is every ref there is.
  defp refs(path, branch, snapshot, id) do
    {given, record} =
      case given(path) do
        {:ok, given} -> {given, :ok}
        error -> {MapSet.new(), error}
      end

    case Git.refs(path, [], :confined) do
      {:ok, held} ->
        taken =
          cond do
            id != nil -> :ok
            Map.has_key?(held, "refs/heads/" <> branch) -> snapshot
            true -> {:lost, "the task's branch is not in it any more"}
          end

        [taken, record, other_refs(held, branch, id, given), nothing_loose(path, held, given)]

      {:error, {:git, output}} ->
        [failed("list the branches, tags and stashes of", path, output)]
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

  @git_files ~w(HEAD config index objects refs packed-refs logs info description branches
                ORIG_HEAD FETCH_HEAD COMMIT_EDITMSG opencode)
  @info_files ~w(exclude refs)
  # With the value too, since `core.fileMode=false` hides a change.
  @settings ~w(core.repositoryformatversion=0 core.repositoryformatversion=1 core.filemode=true
               core.bare=false core.logallrefupdates=true)
  @any_value ~w(extensions.objectformat user.name user.email)
  @per_branch ~w(remote merge rebase pushremote)

  defp usual(path) do
    folder = Path.join(path, ".git")

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(folder),
         {:ok, names} <- File.ls(folder),
         {:ok, inside} <- usual_info(folder) do
      more = (names -- @git_files) ++ Enum.map(inside -- @info_files, &("info/" <> &1))

      files =
        if more == [],
          do: :ok,
          else: {:lost, "its git folder has more than a new one: #{some(more)}"}

      [files, usual_settings(path)]
    else
      _other -> [{:error, {:git, "its git folder is not one the server made"}}]
    end
  end

  defp usual_settings(path) do
    with {:ok, bare} <- Git.confined(path, ["rev-parse", "--is-bare-repository"]),
         "false\n" <- bare,
         {:ok, settings} <- Git.confined(path, ["config", "--local", "--list", "-z"]),
         [] <- settings |> String.split(<<0>>, trim: true) |> Enum.flat_map(&unusual/1) do
      :ok
    else
      [_ | _] = names -> {:lost, "settings of its own: #{some(names)}"}
      {:error, {:git, output}} -> failed("read the settings of", path, output)
      _bare -> {:error, {:git, "its git folder is not one the server made"}}
    end
  end

  defp usual_info(folder) do
    with {:error, :enoent} <- File.ls(Path.join(folder, "info")), do: {:ok, []}
  end

  # A setting's name when it is not one of the usual, and never its value.
  defp unusual(setting) do
    [name | value] = String.split(setting, "\n", parts: 2)

    usual? =
      case name do
        "remote." <> _ -> true
        "branch." <> rest -> rest |> String.split(".") |> List.last() |> Kernel.in(@per_branch)
        _ -> name in @any_value or Enum.join([name | value], "=") in @settings
      end

    if usual?, do: [], else: [name]
  end

  # A submodule's folder is empty until it is filled, and then it is a
  # repository of its own, which nothing here looks into.
  defp no_submodule(path) do
    with {:ok, listing} <- Git.confined(path, ["ls-files", "--stage", "-z"]) do
      filled =
        for "160000 " <> rest <- String.split(listing, <<0>>, trim: true),
            [_, name] <- [String.split(rest, "\t", parts: 2)],
            File.ls(Path.join(path, name)) not in [{:ok, []}, {:error, :enoent}],
            do: name

      if filled == [], do: :ok, else: {:lost, "submodules: #{some(filled)}"}
    else
      {:error, {:git, output}} -> failed("list the submodules of", path, output)
    end
  end

  defp other_refs(held, branch, id, given) do
    case for {name, at} = ref <- held,
             {name, at} != {"refs/heads/" <> branch, id},
             given_line(ref) not in given,
             do: name do
      [] -> :ok
      names -> {:lost, "branches, tags or stashes of its own: #{some(names)}"}
    end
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
             ~w(fsck --connectivity-only --unreachable --no-reflogs --no-progress) ++
               Enum.uniq(Map.values(held) ++ lines(known))
           ) do
      case for "unreachable " <> <<kind::binary-size(3), _::binary>> <- lines(found),
               kind in ["com", "tag"],
               do: kind do
        [] ->
          :ok

        loose ->
          {:lost, "#{length(loose)} commits or tags that are on no branch, such as amended ones"}
      end
    else
      {:error, {:git, output}} -> failed("check", path, output)
    end
  end

  # Names a task chose, so only a few, on one line.
  defp some(names) do
    shown =
      names
      |> Enum.sort()
      |> Enum.take(3)
      |> Enum.map_join(", ", &(&1 |> printable() |> String.slice(0, 100)))

    if length(names) > 3, do: shown <> " and #{length(names) - 3} more", else: shown
  end

  defp printable(name),
    do: name |> String.replace_invalid("?") |> String.replace(~r/[[:cntrl:]]/u, "?")

  @doc "Deletes the task's repository at `path`, with the server's record of it."
  def delete(path) do
    with {:ok, _} = done <- File.rm_rf(path) do
      File.rm(path <> ".given")
      done
    end
  end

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

  defp carry(source, path, ref) do
    Git.with_folder(fn whole ->
      Git.with_folder(fn apart ->
        with :ok <- Git.bundle(path, whole, [ref]),
             {:ok, held} <- Git.empty(apart, Git.object_format(source)),
             :ok <- Git.take(held, whole, ["#{ref}:#{ref}"], :all),
             {:ok, id} <- tip(held, ref, :confined) do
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

        output =~ "more refs than the server reads" ->
          "it has more of them than the server reads"

        true ->
          "git did not accept it"
      end

    Logger.warning("The server's git could not #{what} the task's repository at #{path}: #{why}")
    {:error, {:git, "the server could not #{what} the task's own repository: #{why}"}}
  end
end
