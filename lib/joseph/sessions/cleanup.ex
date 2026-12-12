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
    * `:df` is the `df` command (default `"df"`).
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
  it is not archived or its grace period is over. The sweep runs every
  hour or so, so they go at that time or a little after, unless the disk
  runs short of space first.
  """
  def removal_due(%Session{
        status: "archived",
        cleaned_up_at: nil,
        archived_at: %DateTime{} = at
      }),
      do: DateTime.add(at, Joseph.Preferences.archive_days() * 86_400, :second)

  def removal_due(_session), do: nil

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

  # The sessions whose files were taken over and are not yet all gone.
  defp retry do
    unfinished =
      Repo.all(
        from s in Session,
          where: s.status == "archived",
          where: not is_nil(s.cleaned_up_at) and is_nil(s.files_removed_at),
          order_by: [s.archived_at, s.id],
          select: s.id
      )

    for id <- unfinished, do: finish(Repo.get!(Session, id), :retry)
    :ok
  end

  # While a disk is short of space, the oldest archives on it go first.
  # Archives whose files are on another disk are left alone.
  defp sweep_for_space do
    case low_disks() do
      low when map_size(low) == 0 ->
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
          |> Enum.reduce_while({low, []}, fn session, {low, cleaned} ->
            with path when is_binary(path) <- files_path(session),
                 {:ok, %{mount: mount}} <- disk(path),
                 true <- Map.has_key?(low, mount),
                 :ok <- clean_up(session.id, session.archived_at) do
              low = if low_disk?(path), do: low, else: Map.delete(low, mount)

              if low == %{},
                do: {:halt, {low, [session.id | cleaned]}},
                else: {:cont, {low, [session.id | cleaned]}}
            else
              _ -> {:cont, {low, cleaned}}
            end
          end)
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

  # The disks that hold the workspaces and the scratch areas and are short
  # of space, by where they are mounted. The two locations can be on
  # different disks.
  defp low_disks do
    for location <- [:workspaces, :scratch],
        path = Joseph.Paths.get(location),
        low_disk?(path),
        {:ok, %{mount: mount}} <- [disk(path)],
        into: %{},
        do: {mount, path}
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
    with percent when is_number(percent) <- config(:low_disk_percent, 10),
         {:ok, %{size: size, free: free}} when size > 0 <- disk(path) do
      free * 100 < size * percent
    else
      _ -> false
    end
  end

  # The size and free space, in kilobytes, of the disk that holds `path`,
  # and where it is mounted.
  defp disk(path) do
    case Joseph.Command.run(config(:df, "df"), ["-Pk", existing(path)],
           timeout: 10_000,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        with {:ok, disk} <- parse_df(output) do
          {:ok, disk}
        else
          :error ->
            Logger.warning("Could not read the free space of #{path} from df: #{inspect(output)}")
            :error
        end

      {output, _status} ->
        Logger.warning("Could not read the free space of #{path} from df: #{inspect(output)}")
        :error
    end
  rescue
    ErlangError -> :error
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
      finish(Repo.get!(Session, session_id), :first)
      :ok
    else
      :skipped
    end
  end

  # Removes what can go. Only when nothing is left is the session marked
  # with `files_removed_at` and a `files_removed` event, which the card of
  # an archived task shows. A workspace kept for another task, or for work
  # that is not committed, is said so in the log the first time only; the
  # next sweeps try again quietly.
  defp finish(session, attempt) do
    if remove_files(session, attempt) == :done do
      {count, _} =
        Repo.update_all(
          from(s in Session, where: s.id == ^session.id and is_nil(s.files_removed_at)),
          set: [files_removed_at: DateTime.utc_now()]
        )

      if count == 1 and removes_anything?(session) do
        Sessions.append_event(session.id, %{type: "files_removed", sender: "server"})
      end
    end
  end

  # A named workspace is the user's to remove, and the direct lane's
  # checkout is for the next task, so for those there is nothing to do and
  # nothing to say. A session with no directory of its own to work in was
  # given one to start in, and that goes.
  defp remove_files(session, attempt) do
    case Workspaces.get(session.workspace_id) do
      nil ->
        remove_private_dir(session, attempt)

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

  defp remove_private_dir(session, attempt) do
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
  end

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
        if attempt == :first do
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
