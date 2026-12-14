defmodule Joseph.Workspaces.Overview do
  @moduledoc """
  Every workspace the server knows about, one entry each, for the
  workspaces overlay (`JosephWeb.WorkspacesComponent`). Read-only: it
  changes nothing.

  The entries come from two places:

    * the repositories listed under `config :joseph, :repos`
      (`Joseph.Workspaces.repos/1`), each the listed checkout, with its git
      mode. The direct lane works in the listed checkout itself, so its
      row is not an entry of its own: the repository's entry carries its
      lane, branch and tasks, and the directory is listed (and measured)
      once;
    * the `workspaces` table, every row whose directory the server has
      not removed (`Joseph.Workspaces.list/0`): task branch worktrees,
      named workspaces, scratch areas, and the private directory of a
      task with workspace `none` while that directory is there. A row kept
      after its task was archived, for the grace period, is among them. A
      direct-lane row that still points at Joseph's old clone, from before
      the direct lane used the listed checkout, is listed on its own until
      it is pointed at the listed checkout
      (`Joseph.Workspaces.repoint_direct/2`).

  Each entry is a map with:

    * `:id`, unique among the entries and safe in a DOM id;
    * `:kind`, one of `:repo` (a listed repository), `:worktree` (a
      `repo` workspace on the branch lane), `:clone` (Joseph's old clone
      for the direct lane, until its row is pointed at the listed
      checkout), `:named`, `:scratch` and `:none`;
    * `:name`, `:path`, and for git kinds `:repo`, `:mode` (the
      repository's git mode), `:default_lane` (the lane a request that
      names none gets: `branch` for `mixed` and `branch`, `direct` for
      `direct`), `:lane` and `:branch`;
    * `:task`, the newest session that used the workspace (`id`, `name`,
      `status`), or `nil`, and `:tasks`, how many have.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @kinds [:repo, :named, :worktree, :clone, :scratch, :none]

  @doc "The kinds, in the order `list/0` sorts them."
  def kinds, do: @kinds

  @doc "The entries, by kind in the order of `kinds/0` and then by name."
  def list do
    rows = Workspaces.list()
    tasks = tasks_by_workspace(Enum.map(rows, & &1.id))
    {direct, rows} = Enum.split_with(rows, &in_listed_checkout?/1)
    direct = Map.new(direct, &{&1.repo, {&1, Map.get(tasks, &1.id, [])}})

    entries =
      repo_entries(direct) ++ Enum.flat_map(rows, &row_entry(&1, Map.get(tasks, &1.id, [])))

    sort(entries, :type)
  end

  # A direct-lane row whose path is its repository's listed checkout.
  defp in_listed_checkout?(%Workspace{type: "repo", lane: "direct", repo: repo, path: path}),
    do: Workspaces.same_path?(path, Workspaces.repo_path(repo))

  defp in_listed_checkout?(_row), do: false

  @doc """
  Sorts entries: `:type` by kind and then name, or `:size` largest first
  by the figures in `sizes` (path to `%{bytes: ...}`), with those not yet
  measured last, by kind and name.
  """
  def sort(entries, by, sizes \\ %{})

  def sort(entries, :type, _sizes), do: Enum.sort_by(entries, &type_key/1)

  def sort(entries, :size, sizes) do
    Enum.sort_by(entries, fn entry ->
      case sizes[entry.path] do
        %{bytes: bytes} when is_integer(bytes) -> {0, -bytes, type_key(entry)}
        _ -> {1, 0, type_key(entry)}
      end
    end)
  end

  defp type_key(entry),
    do: {Enum.find_index(@kinds, &(&1 == entry.kind)), String.downcase(entry.name), entry.id}

  @doc "The lane a request that names none gets in a repository of `mode`."
  def default_lane("direct"), do: "direct"
  def default_lane(_mode), do: "branch"

  defp repo_entries(direct) do
    for %{name: name, mode: mode} <- Workspaces.repos() do
      entry =
        entry(%{
          id: "repo-" <> slug(name),
          kind: :repo,
          name: name,
          path: Workspaces.repo_path(name),
          repo: name,
          mode: mode,
          default_lane: default_lane(mode)
        })

      case direct[name] do
        {row, sessions} -> with_tasks(%{entry | lane: "direct", branch: row.branch}, sessions)
        nil -> entry
      end
    end
  end

  defp row_entry(%Workspace{type: "repo", lane: "direct"} = row, sessions) do
    mode = Workspaces.repo_mode(row.repo)

    [
      entry(%{
        id: "ws-" <> row.id,
        kind: :clone,
        name: row.repo,
        path: row.path,
        repo: row.repo,
        mode: mode,
        default_lane: default_lane(mode),
        lane: "direct",
        branch: row.branch
      })
      |> with_tasks(sessions)
    ]
  end

  defp row_entry(%Workspace{type: "repo"} = row, sessions) do
    mode = Workspaces.repo_mode(row.repo)

    [
      entry(%{
        id: "ws-" <> row.id,
        kind: :worktree,
        name: row.branch || Path.basename(row.path),
        path: row.path,
        repo: row.repo,
        mode: mode,
        default_lane: default_lane(mode),
        lane: row.lane || "branch",
        branch: row.branch
      })
      |> with_tasks(sessions)
    ]
  end

  defp row_entry(%Workspace{type: "named"} = row, sessions) do
    name = String.replace_prefix(row.vault_path || Path.basename(row.path), "workspaces/", "")

    [
      entry(%{id: "ws-" <> row.id, kind: :named, name: name, path: row.path})
      |> with_tasks(sessions)
    ]
  end

  defp row_entry(%Workspace{type: "scratch"} = row, sessions) do
    [
      entry(%{
        id: "ws-" <> row.id,
        kind: :scratch,
        name: fallback_name(sessions, row),
        path: row.path
      })
      |> with_tasks(sessions)
    ]
  end

  # A `none` workspace has no directory of its own; its task starts in a
  # private one, listed while it is there.
  defp row_entry(%Workspace{type: "none"} = row, [newest | _] = sessions) do
    path = Workspaces.private_dir(newest.id)

    if File.dir?(path) do
      [
        entry(%{id: "ws-" <> row.id, kind: :none, name: fallback_name(sessions, row), path: path})
        |> with_tasks(sessions)
      ]
    else
      []
    end
  end

  defp row_entry(_row, _sessions), do: []

  defp entry(fields) do
    Map.merge(
      %{
        repo: nil,
        mode: nil,
        default_lane: nil,
        lane: nil,
        branch: nil,
        task: nil,
        tasks: 0
      },
      fields
    )
  end

  defp with_tasks(entry, []), do: entry

  defp with_tasks(entry, [newest | _] = sessions) do
    %{
      entry
      | task: %{id: newest.id, name: newest.name, status: newest.status},
        tasks: length(sessions)
    }
  end

  defp fallback_name([%Session{name: name} | _], _row) when is_binary(name) and name != "",
    do: name

  defp fallback_name(_sessions, row), do: "#{row.type} #{String.slice(row.id, 0, 8)}"

  # The sessions of each workspace, newest first, in one query.
  defp tasks_by_workspace([]), do: %{}

  defp tasks_by_workspace(ids) do
    Repo.all(
      from s in Session,
        where: s.workspace_id in ^ids,
        order_by: [desc: s.created_at, desc: s.id],
        select: %Session{
          id: s.id,
          name: s.name,
          status: s.status,
          workspace_id: s.workspace_id,
          created_at: s.created_at
        }
    )
    |> Enum.group_by(& &1.workspace_id)
  end

  defp slug(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")
end
