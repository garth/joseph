defmodule Joseph.Sessions.AutoArchive do
  @moduledoc """
  Archives tasks that finished long ago, so that nobody has to archive
  each one by hand.

  A task that completed or was cancelled is archived once it has been
  finished for `Joseph.Preferences.archive_after_days/0` days (14 unless
  the user chose otherwise on the settings page; 0 turns this off). The
  days count from the task's end, or from the last time it was
  unarchived, so a task somebody took out of the archive is not put
  straight back.

  The archive is the one `Joseph.Sessions.archive/2` makes for anybody
  else: the agent's runtime files go, and what the task worked in is kept
  for the grace period of `Joseph.Sessions.Cleanup` and then removed. So
  that this loses nothing a person would have wanted to look at first, a
  task is left where it is when any of these holds:

    * it failed, or has an `attention` set. The server keeps no record of
      what the user has looked at, so these wait for a person;
    * a question of Joseph's about it is still open in the "Needs you"
      list (`Joseph.Needs.open_about?/1`): an archive would take the
      question off unanswered;
    * something is still owed about its ending (`Joseph.Tasks.Endings`),
      such as an artefact not yet copied;
    * its scratch area is still there. A scratch area goes by its own
      rule, the policy's `workspaces.scratch_ttl`, and an archive would
      give it another date;
    * its worktree, or the direct lane's checkout, has work that is not
      committed or not pushed (`Joseph.Workspaces.unsaved/1`), or git
      gives no answer about it;
    * it has a pull request that is open, or whose state `gh` does not
      tell (`Joseph.Workspaces.pull_request_state/1`).

  A task that waits for an answer is not closed, so it is never looked
  at. A named workspace is never removed by an archive, so a task in one
  can go.

  ## One batch at a time

  `sweep/2` looks at no more than `:auto_batch` tasks (25 unless set
  under `config :joseph, :archive`), oldest end first, and the
  `Joseph.Workspaces.Sweeper` calls it once an hour. So a server with
  hundreds of old tasks archives them over some hours, each with one or
  two git commands and at most one `gh` call, and the task list changes a
  few cards at a time. A sweep returns where it stopped, and the next one
  starts there, so tasks that are kept do not hold up the ones after
  them. After the last task it starts from the oldest again.

  Each archive says `auto_archive` as the reason of its `status_changed`
  event. Nothing is sent to Joseph or to the user.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Tasks.Ending
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @reason "auto_archive"

  @doc "The reason an archive made here gives in its `status_changed` event."
  def reason, do: @reason

  @doc """
  Looks at one batch of the tasks that have been finished for the days
  set, starting after `cursor` (what the last sweep returned, or `nil`
  for the oldest), and archives those that may go. Returns
  `{archived, cursor}`: the IDs of the tasks archived, and where the next
  sweep is to start.
  """
  def sweep(now \\ DateTime.utc_now(), cursor \\ nil) do
    case Joseph.Preferences.archive_after_days() do
      0 ->
        {[], nil}

      days ->
        cutoff = DateTime.add(now, -days * 86_400, :second)
        batch = config(:auto_batch, 25)
        found = candidates(cutoff, cursor, batch)

        archived =
          for session <- found, check(session, cutoff) == :ok, archived?(session), do: session.id

        if archived != [] do
          Logger.info("Archived #{length(archived)} tasks that finished over #{days} days ago")
        end

        {archived, next_cursor(found, batch)}
    end
  end

  defp candidates(cutoff, cursor, batch) do
    query =
      from s in Session,
        where: s.kind in ["worker", "long-running"],
        where: s.status in ["completed", "cancelled"] and is_nil(s.attention),
        where: s.ended_at <= ^cutoff,
        order_by: [s.ended_at, s.id],
        limit: ^batch

    query =
      case cursor do
        {at, id} ->
          where(query, [s], s.ended_at > ^at or (s.ended_at == ^at and s.id > ^id))

        nil ->
          query
      end

    Repo.all(query)
  end

  # A full batch may have more after it. A short one was the end of the
  # list, and the next sweep starts over.
  defp next_cursor(found, batch) when length(found) == batch do
    last = List.last(found)
    {last.ended_at, last.id}
  end

  defp next_cursor(_found, _batch), do: nil

  @doc """
  Whether the finished `session` may be archived by the server itself:
  `:ok`, or `{:keep, why}`. `cutoff` is the time a task has to have been
  left alone since.
  """
  def check(%Session{} = session, %DateTime{} = cutoff) do
    with :ok <- left_alone(session, cutoff),
         :ok <- asked(session),
         :ok <- settled(session),
         :ok <- files(Workspaces.get(session.workspace_id)) do
      pull_request(session.pr_url)
    end
  end

  # An unarchive is somebody's wish to have the task in the list, so the
  # days start again from it.
  defp left_alone(session, cutoff) do
    unarchived =
      Repo.one(
        from e in Event,
          where: e.session_id == ^session.id and e.type == "status_changed",
          where: fragment("json_extract(?, '$.from')", e.payload) == "archived",
          select: max(e.inserted_at)
      )

    if unarchived && DateTime.compare(unarchived, cutoff) == :gt,
      do: {:keep, :unarchived},
      else: :ok
  end

  # An archive settles the questions about the task that are in the
  # "Needs you" list, so one the user has not answered would leave it
  # without a word. One in Later stays there, and holds nothing back.
  defp asked(session) do
    if Joseph.Needs.open_about?(session.id), do: {:keep, :question}, else: :ok
  end

  defp settled(session) do
    if Repo.exists?(from e in Ending, where: e.session_id == ^session.id),
      do: {:keep, :ending},
      else: :ok
  end

  defp files(nil), do: :ok
  defp files(%Workspace{removed_at: %DateTime{}}), do: :ok
  defp files(%Workspace{type: "scratch"}), do: {:keep, :scratch}

  defp files(%Workspace{type: "repo"} = workspace) do
    case Workspaces.unsaved(workspace) do
      # The directory has gone, and the sweep for missing workspaces will say so.
      nil -> :ok
      {:ok, %{uncommitted: [], unpushed: 0}} -> :ok
      {:ok, _unsaved} -> {:keep, :unsaved}
      _no_answer -> {:keep, :git}
    end
  end

  defp files(%Workspace{}), do: :ok

  defp pull_request(nil), do: :ok

  defp pull_request(url) do
    case Workspaces.pull_request_state(url) do
      state when state in [:merged, :closed] -> :ok
      :open -> {:keep, :pull_request}
      :unknown -> {:keep, :pull_request_unknown}
    end
  end

  # The key is the same for every sweep until the task is unarchived, so a
  # repeat is the same archive.
  defp archived?(session) do
    meta = %{
      sender: "server",
      reason: @reason,
      idempotency_key: "#{@reason}:#{session.id}:#{DateTime.to_unix(session.updated_at)}"
    }

    case Sessions.archive(session.id, meta) do
      {:ok, %Session{status: "archived"}} ->
        true

      other ->
        Logger.warning("Could not archive the finished task #{session.id}: #{refusal(other)}")
        false
    end
  catch
    kind, reason ->
      Logger.warning(
        "Could not archive the finished task #{session.id}: " <>
          Joseph.Failure.describe(kind, reason, __STACKTRACE__)
      )

      false
  end

  defp refusal({:error, {:invalid_transition, from, _to}}), do: "it is #{from}"
  defp refusal({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp refusal(_other), do: "the archive was refused"

  defp config(key, default),
    do: :joseph |> Application.get_env(:archive, []) |> Keyword.get(key, default)
end
