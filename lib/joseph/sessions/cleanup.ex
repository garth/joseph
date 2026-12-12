defmodule Joseph.Sessions.Cleanup do
  @moduledoc """
  Removes the files an archived session left on disk, once the grace
  period after its archive is over.

  Archiving stops a session's agent and removes the files written for its
  harness at once, but keeps its files for `Joseph.Preferences.archive_days/0`
  days (seven unless the user chose otherwise on the settings page): its
  scratch area or worktree, or the directory a session with no workspace
  started in. Unarchiving within that time gets everything back as it
  was. Once it is over, `sweep/1` sets the session's `cleaned_up_at` and
  removes them, and unarchiving after that brings back the session but
  not the files.

  A workspace that another session still uses is kept, and so is one that
  an archived session is still keeping for its own grace period; see
  `Joseph.Workspaces.release/1`. So is a worktree with work that is not
  committed. The session's `files_removed_at` stays empty until its files
  are gone, and every sweep tries again until then, which also finishes a
  removal that a restart of the server cut short. A named workspace is the
  user's and is never removed here, and nor is the direct lane's
  checkout. The session's files area is kept too: the conversation may
  still show what is in it.

  Each removal is for one archive of the session, the one whose
  `archived_at` the clean-up read, and checks again, just before it
  deletes anything, that the session is still in that archive: an
  unarchive, or an unarchive and a new archive, that comes first keeps the
  files for the session as it is now. Two removals of one session take
  turns.

  With `0` days the files go when the session is archived, in a process of
  their own (`after_archive/1`), so that a slow removal of a worktree holds
  up neither the session nor whoever archived it.

  When the disk that holds the workspaces, or the one that holds the
  scratch areas, has less free space than
  `config :joseph, :archive, low_disk_percent:` (10 by default; `nil`
  turns it off), a sweep removes before their time the files of archived
  sessions that are on that disk, oldest archive first, until there is
  enough again.

  Configuration, under `config :joseph, :archive`:

    * `:keep_days` is the number of days used when the user has chosen
      none (default 7).
    * `:clean_up` is `:async` (default) or `:inline`, which tests use so
      that a removal at archive has happened when `archive/2` returns.
    * `:low_disk_percent`, as above.
    * `:df` is the `df` command (default `"df"`), and `:df_timeout` how
      long it may take, in milliseconds (default 10 000).
  """

  import Ecto.Query

  require Logger

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @supervisor Joseph.Sessions.CleanupSupervisor

  @doc """
  When the files of the archived `session` are to be removed, or `nil` if
  it is not archived, its grace period is over or its files are gone. The
  sweep runs every hour or so, so they go at that time or a little after,
  unless the disk runs short of space first (see `early?/0`).
  """
  def removal_due(%Session{
        status: "archived",
        cleaned_up_at: nil,
        files_removed_at: nil,
        archived_at: %DateTime{} = at
      }),
      do: DateTime.add(at, Joseph.Preferences.archive_days() * 86_400, :second)

  def removal_due(_session), do: nil

  @doc """
  Whether archived files can go before their grace period is over, because
  the clean-up removes them early when the disk runs short of space.
  """
  def early?, do: is_number(config(:low_disk_percent, 10))

  @doc """
  Puts right, in the transaction that archives `session`, what the clean-up
  holds about its files, and returns the session as it is then. The
  session server calls it, whatever it last read of the row.

  A new archive starts a new grace period for the files, unless they are
  gone already: then there is nothing to keep, and the card must not say
  there is. They are gone when an earlier clean-up found them so, and when
  the workspace was removed while the task was not archived, as a scratch
  area is once its own time is over.
  """
  def on_archive(%Session{id: id} = session) do
    now = DateTime.utc_now()
    row = from(s in Session, where: s.id == ^id)

    if workspace_gone?(session) do
      Repo.update_all(where(row, [s], is_nil(s.files_removed_at)), set: [files_removed_at: now])
    end

    Repo.update_all(where(row, [s], is_nil(s.files_removed_at)), set: [cleaned_up_at: nil])

    Repo.update_all(
      where(row, [s], not is_nil(s.files_removed_at) and is_nil(s.cleaned_up_at)),
      set: [cleaned_up_at: now]
    )

    Repo.get!(Session, id)
  end

  # A scratch area or a task branch's worktree that is no longer there.
  defp workspace_gone?(session) do
    case Workspaces.get(session.workspace_id) do
      %Workspace{lane: "direct"} -> false
      %Workspace{type: type, removed_at: %DateTime{}} when type in ~w(scratch repo) -> true
      _other -> false
    end
  end

  @doc """
  Run after a session is archived, with the session as the archive left
  it. With a grace period of `0` days its files are removed now, away from
  the caller; otherwise the sweep removes them later.
  """
  def after_archive(%Session{id: id, archived_at: archived_at}) do
    if Joseph.Preferences.archive_days() == 0 do
      case config(:clean_up, :async) do
        :inline -> clean_up(id, archived_at)
        _async -> Task.Supervisor.start_child(@supervisor, fn -> clean_up(id, archived_at) end)
      end
    end

    :ok
  end

  @doc """
  Removes the files of every archived session whose grace period is over,
  and earlier ones too while a disk is short of space. Tries again for
  each session whose files were not all removed last time. Returns the IDs
  of the sessions whose grace period this sweep ended.
  """
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -Joseph.Preferences.archive_days() * 86_400, :second)

    due =
      Repo.all(
        from s in Session,
          where: s.status == "archived" and is_nil(s.cleaned_up_at),
          where: s.archived_at <= ^cutoff,
          order_by: [s.archived_at, s.id],
          select: {s.id, s.archived_at}
      )

    cleaned = for {id, archived_at} <- due, clean_up(id, archived_at) == :ok, do: id
    retry()
    cleaned ++ sweep_for_space()
  end

  # The sessions whose files were taken over and are not yet all gone, each
  # with the archive it was taken over in.
  defp retry do
    unfinished =
      Repo.all(
        from s in Session,
          where: s.status == "archived",
          where: not is_nil(s.cleaned_up_at) and is_nil(s.files_removed_at),
          order_by: [s.archived_at, s.id],
          select: {s.id, s.archived_at}
      )

    for {id, archived_at} <- unfinished, do: finish(id, archived_at, :retry)
    :ok
  end

  # While a disk is short of space, the oldest archives on it go first.
  # Archives whose files are on another disk are left alone. Each one's
  # disk is measured just before it goes, and once that disk has room
  # again nothing more goes from it, whatever an earlier measure said.
  defp sweep_for_space do
    case low_disks() do
      [] ->
        []

      low ->
        pending =
          Repo.all(
            from s in Session,
              where: s.status == "archived" and is_nil(s.cleaned_up_at),
              order_by: [s.archived_at, s.id]
          )

        cleaned =
          pending
          |> Enum.reduce_while({MapSet.new(low), []}, &early(&1, &2))
          |> elem(1)
          |> Enum.reverse()

        if cleaned != [] do
          Logger.notice(
            "Disk space is low: removed early the files of #{length(cleaned)} archived tasks"
          )
        end

        cleaned
    end
  end

  defp early(session, {low, cleaned}) do
    with path when is_binary(path) <- files_path(session),
         {:ok, %{mount: mount} = disk} <- disk(path),
         true <- MapSet.member?(low, mount) do
      cond do
        not low?(disk) ->
          low = MapSet.delete(low, mount)
          if MapSet.size(low) == 0, do: {:halt, {low, cleaned}}, else: {:cont, {low, cleaned}}

        clean_up(session.id, session.archived_at) == :ok ->
          {:cont, {low, [session.id | cleaned]}}

        true ->
          {:cont, {low, cleaned}}
      end
    else
      _ -> {:cont, {low, cleaned}}
    end
  end

  # The disks that hold the workspaces and the scratch areas and are short
  # of space, by where they are mounted. The two locations can be on
  # different disks.
  defp low_disks do
    if early?() do
      for location <- [:workspaces, :scratch],
          {:ok, %{mount: mount} = disk} <- [disk(Joseph.Paths.get(location))],
          low?(disk),
          uniq: true,
          do: mount
    else
      []
    end
  end

  # Where on disk the session's files are, or `nil` when it has none the
  # clean-up would remove.
  defp files_path(session) do
    case Workspaces.get(session.workspace_id) do
      nil -> Workspaces.private_dir(session.id)
      %Workspace{type: "none"} -> Workspaces.private_dir(session.id)
      %Workspace{type: "named"} -> nil
      %Workspace{lane: "direct"} -> nil
      %Workspace{removed_at: nil, path: path} -> path
      _removed -> nil
    end
  end

  @doc """
  Whether the disk that holds `path` (the workspaces, unless given) has
  less free space than `:low_disk_percent` of its size. `false` when that
  is off or `df` gives no answer.
  """
  def low_disk?(path \\ Joseph.Paths.get(:workspaces)) do
    with true <- early?(),
         {:ok, disk} <- disk(path) do
      low?(disk)
    else
      _ -> false
    end
  end

  defp low?(%{size: size, free: free}) when size > 0 do
    case config(:low_disk_percent, 10) do
      percent when is_number(percent) -> free * 100 < size * percent
      _off -> false
    end
  end

  defp low?(_disk), do: false

  # The size and free space, in kilobytes, of the disk that holds `path`,
  # and where it is mounted. A disk whose space cannot be read is taken to
  # have enough, so that nothing goes early on a guess, and the log says so.
  defp disk(path) do
    timeout = config(:df_timeout, 10_000)

    case Joseph.Command.run(config(:df, "df"), ["-Pk", existing(path)],
           timeout: timeout,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        with :error <- parse_df(output), do: unread(path, inspect(output))

      {output, _status} ->
        unread(path, inspect(output))

      :timeout ->
        unread(path, "no answer within #{timeout} ms")
    end
  rescue
    error in ErlangError -> unread(path, Exception.message(error))
  end

  defp unread(path, why) do
    Logger.warning("Could not read the free space of #{path} from df: #{why}")
    :error
  end

  # The line after the header is `<source> <size> <used> <free> <n>%
  # <mount>`. The source and the mount point can have spaces in them, so
  # the line is read from the four numbers and the percentage in its
  # middle, with the mount point starting with a slash.
  @df_line ~r/^.*?\s+(\d+)\s+(\d+)\s+(\d+)\s+(?:\d+|-)%\s+(\/.*)$/

  @doc false
  def parse_df(output) do
    with [_header, line | _] <- String.split(output, "\n", trim: true),
         [_, size, _used, free, mount] <- Regex.run(@df_line, line) do
      {:ok, %{size: String.to_integer(size), free: String.to_integer(free), mount: mount}}
    else
      _ -> :error
    end
  end

  # The location may not have been made yet; its disk is its parent's.
  defp existing(path) do
    parent = Path.dirname(path)
    if File.dir?(path) or parent == path, do: path, else: existing(parent)
  end

  @doc """
  Ends the grace period of the archived session `session_id` now and
  removes its files. `archived_at` is the archive this is for: the
  session is marked in one update that only passes while it is still in
  that archive and not yet cleaned up, so an unarchive that comes first
  leaves its files alone, so does an unarchive and a new archive (whose
  grace period has only begun), and two removals at once do the work
  once. Returns `:ok`, or `:skipped` when there was nothing to do.
  """
  def clean_up(session_id, archived_at) do
    {count, _} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^session_id and s.status == "archived" and is_nil(s.cleaned_up_at),
          where: s.archived_at == ^archived_at
        ),
        set: [cleaned_up_at: DateTime.utc_now()]
      )

    if count == 1 do
      finish(session_id, archived_at, :first)
      :ok
    else
      :skipped
    end
  end

  # Removes what can go of the files the clean-up took over in the archive
  # `archived_at`. Only when nothing is left is the session marked with
  # `files_removed_at` and a `files_removed` event, which the card of an
  # archived task shows, both in one transaction. A workspace kept for
  # another task, or for work that is not committed, is said so in the log
  # the first time only; the next sweeps try again quietly.
  #
  # A sweep and a removal at archive can come for the same session at
  # once, so the work is done under a lock of the session's own, and only
  # while the session is still in that archive.
  defp finish(session_id, archived_at, attempt) do
    locked(session_id, fn ->
      with %Session{} = session <- claimed(session_id, archived_at),
           :done <- remove_files(session, attempt) do
        if Sessions.files_removed(session_id, removes_anything?(session)) do
          Logger.info("Removed the files of archived session #{session_id}")
        end
      end
    end)
  end

  defp locked(session_id, fun),
    do: :global.trans({{__MODULE__, session_id}, self()}, fun, [node()])

  # The session as it is now, if it is still in the archive `archived_at`,
  # the clean-up has its files and they are not all gone. `nil` once it has
  # been unarchived, or archived again with a new grace period.
  defp claimed(session_id, archived_at) do
    Repo.one(
      from s in Session,
        where: s.id == ^session_id and s.status == "archived" and s.archived_at == ^archived_at,
        where: not is_nil(s.cleaned_up_at) and is_nil(s.files_removed_at)
    )
  end

  # A named workspace is the user's to remove, and the direct lane's
  # checkout is for the next task, so for those there is nothing to do and
  # nothing to say. A session with no directory of its own to work in was
  # given one to start in, and that goes.
  defp remove_files(session, attempt) do
    case Workspaces.get(session.workspace_id) do
      nil ->
        remove_private_dir(session, attempt)

      # The workspace has nothing on disk, so whether another session
      # holds it does not matter here: the directory is this session's.
      %Workspace{type: "none"} = workspace ->
        Workspaces.release(workspace)
        remove_private_dir(session, attempt)

      %Workspace{lane: "direct"} ->
        :done

      %Workspace{type: "named"} ->
        :done

      workspace ->
        release_workspace(session, workspace, attempt)
    end
  end

  defp removes_anything?(session) do
    case Workspaces.get(session.workspace_id) do
      %Workspace{lane: "direct"} -> false
      %Workspace{type: "named"} -> false
      _other -> true
    end
  end

  # The release before it may have waited a long time for the workspace's
  # lock, so the archive is looked at again just before the directory goes.
  defp remove_private_dir(session, attempt) do
    if claimed(session.id, session.archived_at) do
      case File.rm_rf(Workspaces.private_dir(session.id)) do
        {:ok, _} ->
          :done

        {:error, reason, file} ->
          if attempt == :first do
            Sessions.append_event(session.id, %{
              type: "files_kept",
              sender: "server",
              payload: %{path: file, reason: inspect(reason)}
            })
          end

          :kept
      end
    else
      :superseded
    end
  end

  # `Workspaces.release/1` counts, under the workspace's lock, the sessions
  # that hold the workspace. A session unarchived or archived again since
  # it was claimed is one of them, so its files stay, and nothing is said
  # in a log that is no longer about this archive.
  defp release_workspace(session, workspace, attempt) do
    payload = %{workspace_id: workspace.id, path: workspace.path}

    case Workspaces.release(workspace) do
      {:removed, _workspace} ->
        append(session, %{type: "workspace_removed", payload: payload})
        :done

      # Removed by another session's clean-up, or by the workspace sweep.
      {:kept, :already_removed} ->
        :done

      # Promoted to a named workspace while this was under way.
      {:kept, :named} ->
        :done

      {:kept, reason} ->
        if attempt == :first and claimed(session.id, session.archived_at) do
          append(session, %{
            type: "workspace_kept",
            payload: Map.put(payload, :reason, kept(reason))
          })
        end

        :kept
    end
  end

  defp append(session, event),
    do: Sessions.append_event(session.id, Map.put(event, :sender, "server"))

  defp kept({:git, output}), do: output
  defp kept(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp kept(reason), do: inspect(reason)

  defp config(key, default),
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(key, default)
end
