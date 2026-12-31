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

  The folders of the session's sandbox (`Joseph.Sandbox.remove/1`) go
  with its files, whatever kind of workspace it had. The files are not
  marked gone while any of those folders is left, and each sweep tries
  again.

  ## What may delete

  Deletion fails safe. Files go only on a check made just before they go,
  under two locks: one of the session's own and the lock of its workspace
  (`Joseph.Workspaces.lock/2`). `Joseph.Sessions.archive/2` and
  `Joseph.Sessions.unarchive/2` take both (`holding/2`), and so do
  `Joseph.Workspaces.occupy/2` and the workspace sweep the second, so no
  archive, unarchive, new task or other removal can come between that
  check and the delete. The check passes only when all of these hold:

    * the session is still archived, in the archive the removal is for
      (the same `archived_at`), and its files are not marked gone;
    * its grace period is over at that moment, as the setting stands
      then, or the disk that holds the files is short of space at that
      moment (a fresh `df`, read under the locks);
    * for a workspace, no other session holds it (`release/1`, read
      under the same lock);
    * the artefacts the task named have been copied
      (`Joseph.Tasks.Endings`).

  Anything else keeps the files: a lock that is not free after a few
  tries, a `df` that gives no answer, an archive that has changed, a
  grace period that the setting has made longer. A removal that only the
  low disk allowed and that did not finish (work not committed, another
  task in the workspace) gives its claim back, so the session holds its
  files again until its own time, and no later sweep finishes it unless
  the disk is short of space again then. `cleaned_up_at` stays set only
  for a session whose grace period is over.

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
    * `:lock_tries` is how many more times a removal asks for a session's
      lock before it leaves the files for the next sweep (default 5, a
      few seconds in all).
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
  Runs `fun` while no removal of the session's files can run: under the
  session's own lock and its workspace's. `Joseph.Sessions.archive/2` and
  `Joseph.Sessions.unarchive/2` change the session's status this way, so
  that a removal's last check before it deletes still holds when it does.
  It waits for a removal under way to finish. Returns what `fun` returns.
  """
  def holding(session_id, fun) when is_function(fun, 0) do
    locked(session_id, :infinity, fn ->
      case Workspaces.get(workspace_id(session_id)) do
        %Workspace{} = workspace -> Workspaces.lock(workspace, fun)
        nil -> fun.()
      end
    end)
  end

  defp workspace_id(session_id) do
    Repo.one(from s in Session, where: s.id == ^session_id, select: s.workspace_id)
  rescue
    Ecto.Query.CastError -> nil
  end

  @doc """
  Puts right, in the transaction that archives `session`, what the clean-up
  holds about its files, and returns the session as it is then. The
  session server calls it, whatever it last read of the row.

  A new archive starts a new grace period for the files, unless they are
  gone already: then there is nothing to keep, and the card must not say
  there is. They are gone when an earlier clean-up found them so, when the
  workspace was removed while the task was not archived, as a scratch area
  is once its own time is over, and when a task with no workspace of its
  own has no directory left to start in.
  """
  def on_archive(%Session{id: id} = session) do
    now = DateTime.utc_now()
    row = from(s in Session, where: s.id == ^id)

    if files_gone?(session) do
      Repo.update_all(where(row, [s], is_nil(s.files_removed_at)), set: [files_removed_at: now])
    end

    Repo.update_all(where(row, [s], is_nil(s.files_removed_at)), set: [cleaned_up_at: nil])

    Repo.update_all(
      where(row, [s], not is_nil(s.files_removed_at) and is_nil(s.cleaned_up_at)),
      set: [cleaned_up_at: now]
    )

    Repo.get!(Session, id)
  end

  # A scratch area or a task branch's worktree that is no longer there, or
  # the directory a task with no workspace started in. A named workspace
  # and the direct lane's checkout are never the clean-up's to remove.
  # The folders of the session's sandbox are files of its own as well, so
  # while they are there the clean-up still has them to remove.
  defp files_gone?(session) do
    case Workspaces.get(session.workspace_id) do
      %Workspace{lane: "direct"} ->
        false

      %Workspace{type: "named"} ->
        false

      %Workspace{type: type, removed_at: %DateTime{}} when type in ~w(scratch repo) ->
        no_sandbox?(session)

      %Workspace{type: type} when type in ~w(scratch repo) ->
        false

      _none ->
        not File.exists?(Workspaces.private_dir(session.id)) and no_sandbox?(session)
    end
  end

  defp no_sandbox?(session) do
    folder = Path.dirname(Joseph.Sandbox.home(session.id))
    not sandboxed?(session) or match?({:error, :enoent}, File.lstat(folder))
  end

  # Whether the session ever had a sandbox, by its row, which says so
  # before the sandbox's folders are made and is never set back. What is
  # at their path for any other session is not the server's to remove.
  defp sandboxed?(%Session{id: id}),
    do: Repo.exists?(from s in Session, where: s.id == ^id and s.sandbox)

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
  Removes the files of every archived session whose grace period is over
  at `now`, and earlier ones too while a disk is short of space. Tries
  again for each session whose files were not all removed last time.
  Returns the IDs of the sessions whose grace period this sweep ended, and
  of those whose files it removed early.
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

    ended = for {id, archived_at} <- due, match?({:claimed, _}, run(id, archived_at, now)), do: id
    retry(now)
    settle_gone()
    ended ++ sweep_for_space(now)
  end

  @doc """
  Marks gone the files of archived sessions whose scratch area or worktree
  has been removed already, whatever is left of their grace period, and
  returns their IDs. A workspace goes before its time when its directory
  was found missing (`Joseph.Workspaces.sweep_missing/0`), and there is
  then nothing for the session to keep or for an unarchive to bring back.
  Each is checked under the session's lock, in the archive it was found
  in, as a removal is.
  """
  def settle_gone do
    found =
      Repo.all(
        from s in Session,
          join: w in Workspace,
          on: w.id == s.workspace_id,
          where: s.status == "archived" and is_nil(s.files_removed_at),
          where: w.type in ["scratch", "repo"] and not is_nil(w.removed_at),
          where: is_nil(w.lane) or w.lane != "direct",
          order_by: [s.archived_at, s.id],
          select: {s.id, s.archived_at}
      )

    for {id, archived_at} <- found,
        locked(id, config(:lock_tries, 5), fn -> settle(id, archived_at) end) == :gone,
        do: id
  end

  defp settle(session_id, archived_at) do
    with %Session{} = session <- current(session_id, archived_at),
         %Workspace{removed_at: %DateTime{}} <- Workspaces.get(session.workspace_id) do
      claim(session)
      # The workspace's own `workspace_removed` event has told the session.
      files_removed(session, false)
      :gone
    else
      _ -> :skipped
    end
  end

  # The sessions whose files were taken over and are not yet all gone, each
  # with the archive it was taken over in. Each is checked again as if for
  # the first time, so one whose grace period the setting has since made
  # longer keeps its files.
  defp retry(now) do
    unfinished =
      Repo.all(
        from s in Session,
          where: s.status == "archived",
          where: not is_nil(s.cleaned_up_at) and is_nil(s.files_removed_at),
          order_by: [s.archived_at, s.id],
          select: {s.id, s.archived_at}
      )

    for {id, archived_at} <- unfinished, do: run(id, archived_at, now)
    :ok
  end

  # While a disk is short of space, the oldest archives on it go first.
  # Archives whose files are on another disk are left alone. Each one's
  # disk is measured before it is tried, and once that disk has room
  # again nothing more goes from it; the removal measures it once more
  # under its locks, just before it deletes anything.
  defp sweep_for_space(now) do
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

        {_low, ended, removed} =
          Enum.reduce_while(pending, {MapSet.new(low), [], 0}, &early(&1, &2, now))

        if removed > 0 do
          Logger.notice("Disk space is low: removed early the files of #{removed} archived tasks")
        end

        Enum.reverse(ended)
    end
  end

  defp early(session, {low, ended, removed} = acc, now) do
    with path when is_binary(path) <- files_path(session),
         {:ok, %{mount: mount} = disk} <- disk(path),
         true <- MapSet.member?(low, mount) do
      if low?(disk) do
        case run(session.id, session.archived_at, now) do
          {:claimed, :removed} -> {:cont, {low, [session.id | ended], removed + 1}}
          {:claimed, _gone_or_kept} -> {:cont, {low, [session.id | ended], removed}}
          :skipped -> {:cont, acc}
        end
      else
        low = MapSet.delete(low, mount)
        acc = {low, ended, removed}
        if MapSet.size(low) == 0, do: {:halt, acc}, else: {:cont, acc}
      end
    else
      _ -> {:cont, acc}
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
  defp files_path(session), do: files_path(session, Workspaces.get(session.workspace_id))

  defp files_path(session, nil), do: Workspaces.private_dir(session.id)
  defp files_path(session, %Workspace{type: "none"}), do: Workspaces.private_dir(session.id)
  defp files_path(_session, %Workspace{type: "named"}), do: nil
  defp files_path(_session, %Workspace{lane: "direct"}), do: nil
  defp files_path(_session, %Workspace{removed_at: nil, path: path}), do: path
  defp files_path(_session, _removed), do: nil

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
  Removes the files of the archived session `session_id`, if they may go
  at `now`: see "What may delete" above. `archived_at` is the archive this
  is for, so an unarchive that comes first leaves the files alone, and so
  does an unarchive and a new archive, whose grace period has only begun.
  Returns `:ok` when the session's grace period is over (or its files went
  early), whether or not every file could go yet, and `:skipped` when
  nothing was done.
  """
  def clean_up(session_id, archived_at, now \\ DateTime.utc_now()) do
    case run(session_id, archived_at, now) do
      {:claimed, _result} -> :ok
      :skipped -> :skipped
    end
  end

  # `{:claimed, result}` when the clean-up holds the session's files at the
  # end, or gave them up because they are gone: `:removed`, `:gone`
  # (removed by someone else, or never there), `:nothing` (a named
  # workspace or the direct lane's checkout, which stay) or `:kept`.
  # `:skipped` otherwise, the files left as they were and the session
  # holding them.
  defp run(session_id, archived_at, now) do
    case locked(session_id, config(:lock_tries, 5), fn ->
           attempt(session_id, archived_at, now)
         end) do
      :aborted ->
        Logger.info("Left the files of archived session #{session_id}: it was busy")
        :skipped

      result ->
        result
    end
  end

  defp attempt(session_id, archived_at, now) do
    with %Session{} = session <- current(session_id, archived_at) do
      case Workspaces.get(session.workspace_id) do
        nil ->
          private_dir(session, nil, now)

        %Workspace{type: "none"} = workspace ->
          Workspaces.lock(workspace, fn -> private_dir(session, workspace, now) end)

        %Workspace{} = workspace ->
          Workspaces.lock(workspace, fn -> workspace(session, workspace, now) end)
      end
    else
      nil -> :skipped
    end
  end

  # The session as it is now, if it is still archived in the archive
  # `archived_at`, its files are not marked gone and no artefact is still
  # to be copied from them. Read under the session's lock, which every
  # change to the first two takes.
  defp current(session_id, archived_at) do
    Repo.one(
      from s in Session,
        where: s.id == ^session_id and s.status == "archived" and s.archived_at == ^archived_at,
        where: is_nil(s.files_removed_at),
        where: s.id not in subquery(Joseph.Tasks.Endings.awaiting_artefacts())
    )
  end

  # Why the files may go now: `:due` once the grace period is over, as the
  # setting stands now, or `:early` while the disk that holds `path` is
  # short of space, measured now. `nil` when neither holds.
  defp allowed(session, path, now) do
    due = DateTime.add(session.archived_at, Joseph.Preferences.archive_days() * 86_400, :second)

    cond do
      DateTime.compare(due, now) != :gt -> :due
      is_binary(path) and early?() and low_disk?(path) -> :early
      true -> nil
    end
  end

  # The directory a session with no workspace of its own started in.
  defp private_dir(session, workspace, now) do
    dir = Workspaces.private_dir(session.id)

    with %Session{} = session <- current(session.id, session.archived_at),
         why when why != nil <- allowed(session, dir, now) do
      first? = claim(session)

      case File.rm_rf(dir) do
        {:ok, _} ->
          # A workspace of type `none` has nothing on disk, and is only
          # marked removed.
          if workspace, do: Workspaces.release(workspace)
          files_removed(session, true)
          {:claimed, :removed}

        {:error, reason, file} ->
          if first? and why == :due do
            append(session, %{type: "files_kept", payload: %{path: file, reason: inspect(reason)}})
          end

          kept(session, why)
      end
    else
      nil -> give_back(session)
    end
  end

  # A scratch area or a worktree, read again under its lock, which is
  # held until the directory is gone or kept. A named workspace (one
  # promoted since the clean-up looked) and the direct lane's checkout are
  # not removed, and there is nothing to do for them but to mark the
  # session's part done once its grace period is over.
  defp workspace(session, workspace, now) do
    workspace = Workspaces.get(workspace.id) || workspace
    path = files_path(session, workspace)

    with %Session{} = session <- current(session.id, session.archived_at),
         why when why != nil <- allowed(session, path, now) do
      if path == nil do
        if why == :due, do: nothing_left(session, workspace), else: give_back(session)
      else
        first? = claim(session)
        release(session, workspace, why, first?)
      end
    else
      nil -> give_back(session)
    end
  end

  defp nothing_left(session, %Workspace{removed_at: %DateTime{}, type: type})
       when type in ~w(scratch repo) do
    claim(session)
    files_removed(session, true)
    {:claimed, :gone}
  end

  defp nothing_left(session, _named_or_direct) do
    claim(session)
    files_removed(session, false)
    {:claimed, :nothing}
  end

  # `Workspaces.release/1` counts, under the lock held here, the sessions
  # that hold the workspace, this one no longer among them.
  defp release(session, workspace, why, first?) do
    payload = %{workspace_id: workspace.id, path: workspace.path}

    case Workspaces.release(workspace) do
      {:removed, _workspace} ->
        append(session, %{type: "workspace_removed", payload: payload})
        files_removed(session, true)
        {:claimed, :removed}

      {:kept, :already_removed} ->
        files_removed(session, true)
        {:claimed, :gone}

      {:kept, reason} when reason in [:named, :direct] ->
        files_removed(session, false)
        {:claimed, :nothing}

      {:kept, reason} ->
        if first? and why == :due do
          append(session, %{
            type: "workspace_kept",
            payload: Map.put(payload, :reason, reason_text(reason))
          })
        end

        kept(session, why)
    end
  end

  # Files that could not all go. Once the grace period is over the
  # clean-up keeps them and tries again; a removal only the low disk
  # allowed gives them back to the session until its own time.
  defp kept(_session, :due), do: {:claimed, :kept}
  defp kept(session, :early), do: give_back(session)

  # Takes the files over in the archive the session is in: from now on it
  # no longer holds its workspace. Returns whether this is the first time.
  defp claim(session) do
    {count, _} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^session.id and s.status == "archived",
          where: s.archived_at == ^session.archived_at and is_nil(s.files_removed_at),
          where: is_nil(s.cleaned_up_at)
        ),
        set: [cleaned_up_at: DateTime.utc_now()]
      )

    count == 1
  end

  # The session holds its files again, as before any claim.
  defp give_back(session) do
    Repo.update_all(
      from(s in Session,
        where: s.id == ^session.id and s.status == "archived",
        where: s.archived_at == ^session.archived_at and is_nil(s.files_removed_at),
        where: not is_nil(s.cleaned_up_at)
      ),
      set: [cleaned_up_at: nil]
    )

    :skipped
  end

  # Marks the files gone, for the archive the removal is for, with a
  # `files_removed` event when something was there to remove. The folders
  # of the session's sandbox go with its files. While something of them
  # is left the files are not marked gone, so the clean-up keeps the
  # session and the next sweep tries again.
  defp files_removed(session, event?) do
    case if(sandboxed?(session), do: Joseph.Sandbox.remove(session.id), else: :ok) do
      :ok ->
        if Sessions.files_removed(session.id, session.archived_at, event?) and event? do
          Logger.info("Removed the files of archived session #{session.id}")
        end

      {:error, reason} ->
        Logger.warning(
          "Could not remove the sandbox's folders of archived session #{session.id}, " <>
            "and will try again: #{Joseph.Failure.name(reason)}"
        )
    end
  end

  defp append(session, event),
    do: Sessions.append_event(session.id, Map.put(event, :sender, "server"))

  # A lock of the session's own, which a process that holds it can take
  # again, as `:global` would let it go at the inner exit. `tries` is how
  # many more times to ask when it is taken, or `:infinity`; `:aborted`
  # when it never came free.
  defp locked(session_id, tries, fun) do
    key = {__MODULE__, :locked, session_id}

    if Process.get(key) do
      fun.()
    else
      :global.trans(
        {{__MODULE__, session_id}, self()},
        fn ->
          Process.put(key, true)

          try do
            fun.()
          after
            Process.delete(key)
          end
        end,
        [node()],
        tries
      )
    end
  end

  defp reason_text({:git, output}), do: output
  defp reason_text({:partly_removed, _posix} = reason), do: Workspaces.explain(reason)
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)

  defp config(key, default),
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(key, default)
end
