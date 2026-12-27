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

    * `create/4` makes the repository, with the remote's branches and
      tags as the listed checkout has them and the task's branch checked
      out.
    * `refresh/2` brings it what the listed checkout has since learnt of
      the remote.
    * `snapshot/3` takes the task's branch as it stands into the listed
      checkout and gives the commit's id, which is what the server
      pushes.

  A task's repository holds nothing of the listed checkout but what the
  remote has, and the task's branch when the checkout already had one.
  Of what a task does in it, only the commits on its branch reach the
  listed checkout.
  """

  require Logger

  alias Joseph.Workspaces.Git

  @start "refs/joseph/start"

  @doc """
  Makes the repository at `path` from the listed checkout at `source`,
  with `branch` checked out. The branch starts at the checkout's own
  branch of that name when it has one, or else at `base`, a ref of the
  checkout's, or at its current commit with no `base`.
  """
  def create(source, path, branch, base) do
    remote = Git.remote(source)

    start =
      cond do
        Git.branch_exists?(source, branch) -> "refs/heads/" <> branch
        is_binary(base) -> base
        true -> "HEAD"
      end

    with :ok <- File.mkdir(path),
         {:ok, _} <- Git.confined(path, ["init", "--quiet", "--template="], write: :all),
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

        case error do
          {:error, {:git, _reason}} -> error
          {:error, reason} -> {:error, {:git, "the folder could not be made: #{inspect(reason)}"}}
        end
    end
  end

  @doc """
  Brings the repository at `path` the remote's branches and tags as the
  listed checkout at `source` has them now. Nothing is fetched from the
  remote here: the caller does that first, in the listed checkout. A
  branch the remote no longer has goes from the task's repository too,
  and a tag of the task's own stays unless the remote has one of the
  same name.
  """
  def refresh(source, path) do
    case bring(source, path, Git.remote(source), nil) do
      :ok -> :ok
      {:error, {:git, output}} -> failed("bring the remote's branches to", path, output)
    end
  end

  @doc """
  Takes the commit `branch` points at in the task's repository at `path`
  into the listed checkout at `source`, as that checkout's branch of the
  same name, and gives `{:ok, id}`. The id is fixed from then on,
  whatever the task does to its repository.

  The whole branch first goes into an empty repository of the server's
  own, which takes it only when nothing is missing. So every commit and
  file the id stands for came from the task's repository, and none is
  made up from what the listed checkout happens to hold. From there the
  listed checkout takes what it lacks, checking each object.

  A commit that a remote already has is not copied, and the checkout's
  branch then stays where it was.
  """
  def snapshot(source, path, branch) do
    ref = "refs/heads/" <> branch

    with {:ok, id} <- tip(path, ref, :confined) do
      cond do
        tip(source, ref, :listed) == {:ok, id} -> {:ok, id}
        published?(source, id) -> {:ok, id}
        true -> carry(source, path, ref)
      end
    else
      {:error, {:git, output}} -> failed("read the branch of", path, output)
    end
  end

  @doc """
  The files in the task's repository at `path` with changes that are not
  committed, and the commits on `branch` that no remote has, as the
  task's repository itself knows the remote: what
  `Joseph.Workspaces.Git.unsaved/2` gives for a worktree. `remote?` says
  whether the listed checkout at `source` has a remote.
  """
  def unsaved(source, path, branch) do
    with {:ok, uncommitted} <- uncommitted(path),
         {:ok, count} <-
           Git.confined(path, [
             "rev-list",
             "--count",
             "refs/heads/" <> branch,
             "--not",
             "--remotes"
           ]),
         {number, ""} <- Integer.parse(String.trim(count)) do
      {:ok, %{uncommitted: uncommitted, unpushed: number, remote?: Git.remote(source) != nil}}
    else
      {:error, {:git, output}} -> failed("read", path, output)
      _other -> failed("read", path, "the count of commits was not a number")
    end
  end

  @doc "The files in the task's repository with changes that are not committed."
  def uncommitted(path) do
    with {:ok, status} <- Git.confined(path, ["status", "--porcelain"]) do
      {:ok, status |> String.split("\n", trim: true) |> Enum.map(&String.slice(&1, 3..-1//1))}
    end
  end

  @doc "The branch checked out in the task's repository, or `nil` for none."
  def current_branch(path) do
    case Git.confined(path, ["rev-parse", "--symbolic-full-name", "HEAD"]) do
      {:ok, "refs/heads/" <> branch} -> String.trim(branch)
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
    cond do
      match = Regex.run(~r{\A(https?|git)://(?:[^/@]*@)?([^/?#@]+)(/[^?#]*)?}, url) ->
        [_, scheme, host | path] = match
        "#{scheme}://#{host}#{path}"

      match = Regex.run(~r{\Assh://(?:([^/@:]+)(?::[^/@]*)?@)?([^/?#@]+)(/[^?#]*)?\z}, url) ->
        [_, user, host | path] = match
        "ssh://#{if user != "", do: user <> "@"}#{host}#{path}"

      url =~ ~r{\A(?:[A-Za-z0-9._-]+@)?[A-Za-z0-9._-]+:(?!//)[^\s]*\z} ->
        url

      url =~ ~r{\A[/.]} and not String.contains?(url, "\n") ->
        url

      true ->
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

  # Brings the task's repository the remote's branches, and the tags on
  # them, as the listed checkout has them, and with `start` the commit
  # the task's branch begins at. The file that carries them holds only
  # what the task's repository says it lacks. A ref that moved to a
  # commit the repository already has cannot travel in that file, so it
  # is set afterwards, and so is a branch that the remote dropped.
  defp bring(source, path, remote, start) do
    prefix = if remote, do: "refs/remotes/#{remote}/"

    with {:ok, wanted} <- wanted(source, prefix),
         {:ok, held} <- held(path, prefix) do
      names = Map.keys(wanted) ++ List.wrap(start)

      cond do
        names == [] ->
          :ok

        start == nil and wanted == held ->
          :ok

        true ->
          lacking = held |> Map.values() |> Enum.uniq()

          refspecs =
            if(start, do: ["+#{start}:#{@start}"], else: []) ++
              if(prefix, do: ["+#{prefix}*:#{prefix}*", "+refs/tags/*:refs/tags/*"], else: [])

          with :ok <- carried(source, path, names ++ ["--not" | lacking], refspecs),
               {:ok, held} <- held(path, prefix) do
            settle(path, prefix, wanted, held)
          end
      end
    end
  end

  defp carried(source, path, revs, refspecs) do
    Git.with_folder(fn folder ->
      case Git.bundle(source, folder, revs) do
        :ok -> Git.take(path, folder, refspecs, :all)
        :empty -> :ok
        error -> error
      end
    end)
  end

  defp wanted(_source, nil), do: {:ok, %{}}

  defp wanted(source, prefix) do
    with {:ok, branches} <- Git.refs(source, [prefix]) do
      # The remote's HEAD is a name for one of its branches.
      branches = Map.delete(branches, prefix <> "HEAD")
      tips = branches |> Map.values() |> Enum.uniq()

      # A tag that is on none of the remote's branches may be the
      # checkout's own, so it stays there.
      tags =
        if tips == [],
          do: {:ok, %{}},
          else: Git.refs(source, Enum.flat_map(tips, &["--merged", &1]) ++ ["refs/tags"])

      with {:ok, tags} <- tags, do: {:ok, Map.merge(branches, tags)}
    end
  end

  defp held(path, nil), do: Git.refs(path, ["refs/tags"], :confined)
  defp held(path, prefix), do: Git.refs(path, [prefix, "refs/tags"], :confined)

  defp settle(path, prefix, wanted, held) do
    moved = for {name, id} <- wanted, held[name] != id, do: [name, id]

    gone =
      for {name, _id} <- held,
          prefix != nil and String.starts_with?(name, prefix),
          not Map.has_key?(wanted, name),
          do: ["-d", name]

    Enum.reduce_while(moved ++ gone, :ok, fn args, :ok ->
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
      id = String.trim(output)
      if Git.id?(id), do: {:ok, id}, else: {:error, {:git, "no commit's id came back"}}
    end
  end

  # Whether the listed checkout already has the commit from a remote, so
  # that there is nothing of the task's to copy.
  defp published?(source, id),
    do:
      match?(
        {:ok, "0" <> _},
        Git.output(source, ["rev-list", "--count", id, "--not", "--remotes"])
      )

  defp carry(source, path, ref) do
    Git.with_folder(fn whole ->
      Git.with_folder(fn apart ->
        with :ok <- Git.bundle(path, whole, [ref]),
             {:ok, held} <- Git.empty(apart),
             :ok <- Git.take(held, whole, ["#{ref}:#{ref}"], :all),
             {:ok, id} <- tip(held, ref, :confined) do
          with :ok <- Git.take(source, apart, ["+#{ref}:#{ref}"], :git),
               {:ok, ^id} <- tip(source, ref, :listed) do
            {:ok, id}
          else
            {:error, {:git, output}} ->
              failed("take the branch into the listed checkout from", path, output)

            _other ->
              failed(
                "take the branch into the listed checkout from",
                path,
                "the branch did not move"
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
    why =
      if to_string(output) =~ "refusing to fetch into branch",
        do: "the branch is checked out in the listed checkout or in a worktree of it",
        else: "git did not accept it"

    Logger.warning("The server's git could not #{what} the task's repository at #{path}: #{why}")
    {:error, {:git, "the server could not #{what} the task's own repository: #{why}"}}
  end
end
