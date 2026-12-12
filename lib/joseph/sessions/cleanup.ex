defmodule Joseph.Sessions.Cleanup do
  @moduledoc """
  Removes the files an archived session left on disk, once the grace
  period after its archive is over.

  Archiving stops a session's agent and removes the files written for its
  harness at once, but keeps its files for `Joseph.Preferences.archive_days/0`
  days (seven unless the user chose otherwise on the settings page): its
  scratch area or worktree, or the directory a session with no workspace
  started in. Unarchiving within that time gets everything back as it
  was. Once it is over, `sweep/1` removes them and sets the session's
  `cleaned_up_at`, and unarchiving after that brings back the session but
  not the files.

  A workspace that another session still uses is kept, and so is one that
  an archived session is still keeping for its own grace period; see
  `Joseph.Workspaces.release/1`. A named workspace is the user's and is
  never removed here, and nor is the direct lane's checkout. The session's
  files area is kept too: the conversation may still show what is in it.

  With `0` days the files go when the session is archived, in a process of
  their own (`after_archive/1`), so that a slow removal of a worktree holds
  up neither the session nor whoever archived it.

  When the disk that holds the workspaces has less free space than
  `config :joseph, :archive, low_disk_percent:` (10 by default; `nil`
  turns it off), a sweep removes the files of archived sessions before
  their time, oldest archive first, until there is enough again.

  Configuration, under `config :joseph, :archive`:

    * `:keep_days` is the number of days used when the user has chosen
      none (default 7).
    * `:clean_up` is `:async` (default) or `:inline`, which tests use so
      that a removal at archive has happened when `archive/2` returns.
    * `:low_disk_percent`, as above.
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
  it is not archived or they are gone already. The sweep runs every hour
  or so, so they go at that time or a little after.
  """
  def removal_due(%Session{
        status: "archived",
        cleaned_up_at: nil,
        archived_at: %DateTime{} = at
      }),
      do: DateTime.add(at, Joseph.Preferences.archive_days() * 86_400, :second)

  def removal_due(_session), do: nil

  @doc """
  Run after a session is archived. With a grace period of `0` days its
  files are removed now, away from the caller; otherwise the sweep removes
  them later.
  """
  def after_archive(session_id) do
    if Joseph.Preferences.archive_days() == 0 do
      case config(:clean_up, :async) do
        :inline -> clean_up(session_id)
        _async -> Task.Supervisor.start_child(@supervisor, fn -> clean_up(session_id) end)
      end
    end

    :ok
  end

  @doc """
  Removes the files of every archived session whose grace period is over,
  and earlier ones too while the disk is short of space. Returns the IDs
  of the sessions cleaned up.
  """
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -Joseph.Preferences.archive_days() * 86_400, :second)

    due =
      Repo.all(
        from s in Session,
          where: s.status == "archived" and is_nil(s.cleaned_up_at),
          where: s.archived_at <= ^cutoff,
          order_by: [s.archived_at, s.id],
          select: s.id
      )

    cleaned = for id <- due, clean_up(id) == :ok, do: id
    cleaned ++ sweep_for_space()
  end

  # While the disk is short of space, the oldest archives go first.
  defp sweep_for_space do
    if low_disk?() do
      pending =
        Repo.all(
          from s in Session,
            where: s.status == "archived" and is_nil(s.cleaned_up_at),
            order_by: [s.archived_at, s.id],
            select: s.id
        )

      cleaned =
        pending
        |> Enum.reduce_while([], fn id, cleaned ->
          cleaned = if clean_up(id) == :ok, do: [id | cleaned], else: cleaned
          if low_disk?(), do: {:cont, cleaned}, else: {:halt, cleaned}
        end)
        |> Enum.reverse()

      if cleaned != [] do
        Logger.notice(
          "Disk space is low: removed early the files of #{length(cleaned)} archived tasks"
        )
      end

      cleaned
    else
      []
    end
  end

  @doc """
  Whether the disk that holds the workspaces has less free space than
  `:low_disk_percent` of its size. `false` when that is off or `df` gives
  no answer.
  """
  def low_disk? do
    with percent when is_number(percent) <- config(:low_disk_percent, 10),
         {:ok, %{size: size, free: free}} when size > 0 <- disk(Joseph.Paths.get(:workspaces)) do
      free * 100 < size * percent
    else
      _ -> false
    end
  end

  # The size and free space, in kilobytes, of the disk that holds `path`.
  defp disk(path) do
    case Joseph.Command.run("df", ["-Pk", existing(path)],
           timeout: 10_000,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        with [_header, line | _] <- String.split(output, "\n", trim: true),
             [_fs, size, _used, free | _] <- String.split(line),
             {size, ""} <- Integer.parse(size),
             {free, ""} <- Integer.parse(free) do
          {:ok, %{size: size, free: free}}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  rescue
    ErlangError -> :error
  end

  # The location may not have been made yet; its disk is its parent's.
  defp existing(path) do
    parent = Path.dirname(path)
    if File.dir?(path) or parent == path, do: path, else: existing(parent)
  end

  @doc """
  Removes the files of the archived session `session_id` now. The session
  is marked first, in one update that only an archived session not yet
  cleaned up passes, so an unarchive that comes first leaves its files
  alone, and two removals at once do the work once. Returns `:ok`, or
  `:skipped` when there was nothing to do.
  """
  def clean_up(session_id) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(s in Session,
          where: s.id == ^session_id and s.status == "archived" and is_nil(s.cleaned_up_at)
        ),
        set: [cleaned_up_at: now]
      )

    if count == 1 do
      remove_files(Repo.get!(Session, session_id))
      # The card of an archived task says when its files go, and now says
      # they have gone.
      Sessions.append_event(session_id, %{type: "files_removed", sender: "server"})
      :ok
    else
      :skipped
    end
  end

  # A named workspace is the user's to remove, so it stays and nothing is
  # logged. A session with no directory of its own to work in was given one
  # to start in, and that goes.
  defp remove_files(session) do
    case Workspaces.get(session.workspace_id) do
      nil ->
        remove_private_dir(session)

      %Workspace{type: "none"} = workspace ->
        Workspaces.release(workspace)
        remove_private_dir(session)

      # The direct lane's checkout is kept for the next task.
      %Workspace{lane: "direct"} ->
        :ok

      %Workspace{type: "named"} ->
        :ok

      workspace ->
        release_workspace(session, workspace)
    end
  end

  defp remove_private_dir(session) do
    File.rm_rf(Workspaces.private_dir(session.id))
    :ok
  end

  defp release_workspace(session, workspace) do
    payload = %{workspace_id: workspace.id, path: workspace.path}

    event =
      case Workspaces.release(workspace) do
        {:removed, _workspace} ->
          %{type: "workspace_removed", payload: payload}

        {:kept, reason} ->
          %{type: "workspace_kept", payload: Map.put(payload, :reason, kept(reason))}
      end

    Sessions.append_event(session.id, Map.put(event, :sender, "server"))
    :ok
  end

  defp kept({:git, output}), do: output
  defp kept(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp kept(reason), do: inspect(reason)

  defp config(key, default),
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(key, default)
end
