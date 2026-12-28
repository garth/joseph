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

  These repositories are all under `root/0`, a folder that holds nothing
  else. No worktree of a listed checkout is in it, and git with the
  server's own reach sees an empty folder in its place.

    * `create/4` makes the repository, with the remote's branches and
      tags as the server last saw them and the task's branch checked out.
    * `refresh/2` brings it what the server has since learnt of the
      remote.
    * `snapshot/3` takes the task's branch as it stands to a ref of the
      server's own in the listed checkout and gives the commit's id,
      which is what the server pushes.
    * `record/3` then moves the listed checkout's own branch on to that
      commit, forward only.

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
  alias Joseph.Workspaces.Git
  alias Joseph.Workspaces.Git.{Call, Hosts}

  @start "refs/joseph/start"

  @doc "The folder that holds every sandboxed task's repository, and nothing else."
  def root, do: Path.join(Paths.get(:workspaces), ".sandboxed")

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
          File.rm_rf(path)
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
  longer has goes from the task's repository too, and a tag of the task's
  own stays unless the remote has one of the same name.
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
  the server's own for this repository holds it there, and none of the
  checkout's branches move: `record/3` does that.

  The whole branch first goes into an empty repository of the server's
  own, which takes it only when nothing is missing. So every commit and
  file the id stands for came from the task's repository, and none is
  made up from what the listed checkout happens to hold. From there the
  listed checkout takes what it lacks, checking each object.

  A commit that a remote already has is not copied, as the listed
  checkout has it from there.
  """
  def snapshot(source, path, branch) do
    ref = "refs/heads/" <> branch

    with {:ok, id} <- tip(path, ref, :confined) do
      if tip(source, ref, :listed) == {:ok, id} or published?(source, id) do
        case Git.confined(source, ["update-ref", taken(path), id], write: :git) do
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
  Moves `branch` in the listed checkout at `source` to the commit that
  `snapshot/3` last took from the repository at `path`, and makes it when
  the checkout has none. It only moves forward, in one step that git
  makes if nobody else moved the branch meanwhile. `:ok` as well when the
  branch has that commit already.

  `{:error, {:git, reason}}` when the branch has commits that the task's
  lacks, or is checked out: it then stays as it is, and the task's
  commits stay where `snapshot/3` put them.
  """
  def record(source, path, branch) do
    ref = "refs/heads/" <> branch
    taken = taken(path)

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

  @doc "Drops the server's own ref for the repository at `path`, once `record/3` was `:ok`."
  def forget(source, path) do
    with {:ok, _} <- Git.confined(source, ["update-ref", "-d", taken(path)], write: :git),
         do: :ok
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
  # with no slash and an id, so it is a name git takes.
  defp taken(path), do: "refs/joseph/taken/" <> Path.basename(path)

  @doc """
  The files in the task's repository at `path` with changes that are not
  committed, and the commits on `branch` that no remote has, as the
  task's repository itself knows the remote: what
  `Joseph.Workspaces.Git.unsaved/2` gives for a worktree. `remote?` says
  whether the listed checkout at `source` has a remote.
  """
  def unsaved(source, path, branch) do
    with {:ok, uncommitted} <- uncommitted(path),
         {:ok, number} <- count(path, ["refs/heads/" <> branch, "--not", "--remotes"]) do
      {:ok, %{uncommitted: uncommitted, unpushed: number, remote?: Git.remote(source) != nil}}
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
    with {:ok, status} <-
           Git.confined(path, [
             "status",
             "--porcelain",
             "--untracked-files=all",
             "--ignore-submodules=none"
           ]),
         {:ok, others} <-
           Git.confined(path, ["ls-files", "--others", "--exclude-per-directory=.gitignore"]),
         {:ok, tracked} <- Git.confined(path, ["ls-files", "-v"]) do
      changed = for line <- lines(status), do: String.slice(line, 3..-1//1)
      # An upper-case letter is a file git looks at, but for `S`.
      unseen =
        for <<mark, " ", file::binary>> <- lines(tracked), mark in ?a..?z or mark == ?S, do: file

      {:ok, Enum.uniq(changed ++ lines(others) ++ unseen)}
    else
      {:error, {:git, output}} -> failed("read", path, output)
    end
  end

  defp lines(output), do: String.split(output, "\n", trim: true)

  @doc """
  How many commits the task's repository holds that are neither on
  `branch` nor on a remote: on another branch, in the stash, under a tag
  or on no branch at all. Nothing takes these from it, so it has to stay
  while there are any. A tag that the remote of the listed checkout at
  `source` has can be on a commit that is on no branch, and does not
  count.
  """
  def left_behind(source, path, branch) do
    with {:ok, wanted, _places} <- wanted(source, Git.remote(source)),
         {:ok, held} <- Git.refs(path, ["refs/tags"], :confined) do
      tags = for {name, id} <- held, wanted[name] == id, uniq: true, do: id
      count(path, ["--all", "HEAD", "--not", "--remotes", "refs/heads/" <> branch, @start | tags])
    else
      {:error, {:git, output}} -> failed("read", path, output)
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

  @doc """
  A remote's address with nothing in it that signs in: a web address
  loses its user, password and query, and an SSH address keeps the user's
  name alone. `nil` for an address of a kind the server does not know,
  which a task's repository then goes without.
  """
  def public_url(url) when is_binary(url) do
    case Hosts.address(url) do
      :local ->
        url

      {:remote, address, _host} ->
        case Regex.run(~r{\A(https?|git)://(?:[^/@]*@)?([^/?#@]+)(/[^?#]*)?}, address) do
          [_, scheme, host | path] -> "#{scheme}://#{host}#{path}"
          # Over SSH, `Hosts` reads no address that holds a password.
          nil -> if(address =~ ~r{\A(https?|git)://}, do: nil, else: address)
        end

      :unknown ->
        nil
    end
  end

  def public_url(_url), do: nil

  defp name_remote(_source, _path, nil), do: :ok

  defp name_remote(source, path, remote) do
    case public_url(Git.remote_url(source, remote)) do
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
         {:ok, held} <- held(path, remote) do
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
  # when it last looked. Before the first look, as with a remote that
  # cannot be reached, it is the branches of the remote as an ordinary
  # fetch left them, and no tag, since nothing says which are the remote's.
  defp wanted(_source, nil), do: {:ok, %{}, []}

  defp wanted(source, remote) do
    seen = Call.seen(remote)
    tracking = "refs/remotes/#{remote}/"

    with {:ok, found} when found == %{} <- Git.refs(source, [seen]),
         {:ok, found} <- Git.refs(source, [tracking]) do
      # The remote's HEAD is a name for one of its branches.
      {:ok, Map.delete(found, tracking <> "HEAD"), [{tracking, tracking}]}
    else
      {:ok, found} ->
        places = [{seen <> "heads/", tracking}, {seen <> "tags/", "refs/tags/"}]
        {:ok, Map.new(found, fn {name, id} -> {moved(name, places), id} end), places}

      error ->
        error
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

  # Whether the listed checkout already has the commit from a remote, so
  # that there is nothing of the task's to copy.
  defp published?(source, id),
    do:
      match?(
        {:ok, "0" <> _},
        Git.output(source, [
          "rev-list",
          "--count",
          id,
          "--not",
          "--remotes",
          "--glob=refs/joseph/remote/*"
        ])
      )

  defp carry(source, path, ref) do
    taken = taken(path)

    Git.with_folder(fn whole ->
      Git.with_folder(fn apart ->
        with :ok <- Git.bundle(path, whole, [ref]),
             {:ok, held} <- Git.empty(apart, Git.object_format(source)),
             :ok <- Git.take(held, whole, ["#{ref}:#{ref}"], :all),
             {:ok, id} <- tip(held, ref, :confined) do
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

        true ->
          "git did not accept it"
      end

    Logger.warning("The server's git could not #{what} the task's repository at #{path}: #{why}")
    {:error, {:git, "the server could not #{what} the task's own repository: #{why}"}}
  end
end
