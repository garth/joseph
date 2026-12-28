defmodule Joseph.Workspaces.Overview do
  @moduledoc """
  Every workspace the server knows about, for the workspaces overlay
  (`JosephWeb.WorkspacesComponent`), as a short list of top-level entries
  that hold the many small ones as children. Read-only: it changes
  nothing.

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

  The top level holds each listed repository, with its worktrees (and an
  old direct clone) as `:children`; each named workspace; and one
  `:scratch_areas` entry whose children are the scratch areas and `none`
  folders. A worktree or clone of a repository no longer listed has no
  parent to go under, so it stays at the top level. Children are sorted
  by their latest activity, newest first.

  Each entry is a map with:

    * `:id`, unique among the entries and safe in a DOM id;
    * `:kind`, one of `:repo` (a listed repository), `:worktree` (a
      `repo` workspace on the branch lane), `:clone` (Joseph's old clone
      for the direct lane, until its row is pointed at the listed
      checkout), `:named`, `:scratch`, `:none` and `:scratch_areas` (the
      group, which has no folder of its own: its `:path` is `nil` and
      `:root` is the scratch location);
    * `:name`, `:path`, and for git kinds `:repo`, `:mode` (the
      repository's git mode), `:default_lane` (the lane a request that
      names none gets: `branch` for `mixed` and `branch`, `direct` for
      `direct`), `:lane` and `:branch`;
    * `:task`, the newest session that used the workspace (`id`, `name`,
      `status`), or `nil`, and `:tasks`, how many have;
    * `:kept`, true for a sandboxed task's own repository that no task
      uses any more and that the server kept, which the user can remove
      (`Joseph.Workspaces.discard/3`);
    * `:children`, a list of entries (empty but for a repository and the
      scratch group), and `:active_at`, the latest change to any of
      the workspace's sessions, or when its row was made if it has none
      (for a parent, the latest of its own and its children's), or `nil`.
  """

  import Ecto.Query

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Icons
  alias Joseph.Workspaces.Workspace

  @kinds [:repo, :named, :worktree, :clone, :scratch_areas]
  @scratch_id "scratch-areas"

  @doc "The kinds of top-level entries, in the order `list/0` sorts them."
  def kinds, do: @kinds

  @doc """
  The top-level entries, by kind in the order of `kinds/0` and then by
  name, each with its `:children` newest activity first.
  """
  def list do
    rows = Workspaces.list()
    tasks = tasks_by_workspace(Enum.map(rows, & &1.id))
    {direct, rows} = Enum.split_with(rows, &in_listed_checkout?/1)
    direct = Map.new(direct, &{&1.repo, {&1, Map.get(tasks, &1.id, [])}})
    # The policy's git mode is read once: `Workspaces.repo_mode/1` reads
    # and parses AGENTS.md on each call, which for a few hundred rows took
    # most of the time of the whole list.
    default_mode = Joseph.Policy.git_mode()
    repos = Workspaces.repos(default_mode)
    modes = Map.new(repos, &{&1.name, &1.mode})
    listed = MapSet.new(repos, & &1.name)

    mode_of = fn repo ->
      Map.get_lazy(modes, repo, fn -> Workspaces.repo_mode(repo, default_mode) end)
    end

    rows = Enum.flat_map(rows, &row_entry(&1, Map.get(tasks, &1.id, []), mode_of))

    {under_repo, rest} =
      Enum.split_with(rows, &(&1.kind in [:worktree, :clone] and MapSet.member?(listed, &1.repo)))

    {scratch, top} = Enum.split_with(rest, &(&1.kind in [:scratch, :none]))
    under_repo = Enum.group_by(under_repo, & &1.repo)

    repos =
      for entry <- repo_entries(repos, direct) do
        children = Map.get(under_repo, entry.repo, [])
        %{entry | children: by_activity(children), active_at: latest([entry | children])}
      end

    icons = Icons.versions()

    (repos ++ top ++ scratch_group(scratch))
    |> Enum.map(&with_icon(&1, icons))
    |> sort(:type)
  end

  # A listed repository and a named workspace show their project's icon
  # where it has one (`Joseph.Workspaces.Icons`).
  defp with_icon(%{kind: :repo, repo: repo} = entry, icons),
    do: %{entry | icon: icon_url({"repo", repo}, icons)}

  defp with_icon(%{kind: :named, name: name} = entry, icons),
    do: %{entry | icon: icon_url({"named", name}, icons)}

  defp with_icon(entry, _icons), do: entry

  defp icon_url({kind, name} = key, icons) do
    if version = icons[key], do: Icons.url(kind, name, version)
  end

  # Every scratch area and `none` folder in one group, so that a server
  # that has run many tasks does not list each of them at the top.
  defp scratch_group([]), do: []

  defp scratch_group(children) do
    [
      entry(%{
        id: @scratch_id,
        kind: :scratch_areas,
        name: "Scratch areas",
        path: nil,
        root: Paths.get(:scratch),
        children: by_activity(children),
        active_at: latest(children)
      })
    ]
  end

  defp by_activity(entries) do
    Enum.sort_by(entries, fn entry ->
      {-unix(entry.active_at), String.downcase(entry.name), entry.id}
    end)
  end

  defp unix(nil), do: 0
  defp unix(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp latest(entries), do: entries |> Enum.map(& &1.active_at) |> latest_at()

  # A direct-lane row whose path is its repository's listed checkout.
  defp in_listed_checkout?(%Workspace{type: "repo", lane: "direct", repo: repo, path: path}),
    do: Workspaces.same_path?(path, Workspaces.repo_path(repo))

  defp in_listed_checkout?(_row), do: false

  @doc """
  The paths of an entry and of its children: what its total is made of.
  """
  def paths(entry) do
    [entry.path | Enum.map(entry.children, & &1.path)] |> Enum.filter(&is_binary/1)
  end

  @doc """
  An entry's size from the figures in `sizes` (path to a
  `Joseph.Workspaces.Sizes` figure): its own folder and its children's
  added up, as far as they are known. A map of `:bytes` (`nil` while
  nothing is measured), `:measured` and `:of` (how many of the paths have
  a figure, of how many), `:own` (the entry's own folder's bytes, or
  `nil`), `:children` (the children's bytes measured so far, or `nil`),
  `:children_measured` and `:partial` (some folder could not be read).
  """
  def total(entry, sizes) do
    own = figure(sizes, entry.path)
    kids = entry.children |> Enum.map(&figure(sizes, &1.path))
    measured_kids = Enum.reject(kids, &is_nil/1)
    figures = Enum.reject([own | kids], &is_nil/1)

    %{
      bytes: if(figures == [], do: nil, else: figures |> Enum.map(& &1.bytes) |> Enum.sum()),
      measured: length(figures),
      of: length(paths(entry)),
      own: own && own.bytes,
      children:
        if(measured_kids == [],
          do: nil,
          else: measured_kids |> Enum.map(& &1.bytes) |> Enum.sum()
        ),
      children_measured: length(measured_kids),
      partial: Enum.any?(figures, & &1.partial)
    }
  end

  defp figure(_sizes, nil), do: nil

  defp figure(sizes, path) do
    case sizes[path] do
      %{bytes: bytes} = size when is_integer(bytes) -> %{bytes: bytes, partial: !!size[:partial]}
      _ -> nil
    end
  end

  @doc """
  Sorts entries: `:type` by kind and then name, or `:size` largest first
  by their totals (`total/2`) from the figures in `sizes` (path to
  `%{bytes: ...}`), with those not yet measured last, by kind and name.
  """
  def sort(entries, by, sizes \\ %{})

  def sort(entries, :type, _sizes), do: Enum.sort_by(entries, &type_key/1)

  def sort(entries, :size, sizes) do
    Enum.sort_by(entries, fn entry ->
      case total(entry, sizes) do
        %{bytes: bytes} when is_integer(bytes) -> {0, -bytes, type_key(entry)}
        _ -> {1, 0, type_key(entry)}
      end
    end)
  end

  defp type_key(entry),
    do:
      {Enum.find_index(@kinds, &(&1 == entry.kind)) || 99, String.downcase(entry.name), entry.id}

  @doc "The lane a request that names none gets in a repository of `mode`."
  def default_lane("direct"), do: "direct"
  def default_lane(_mode), do: "branch"

  defp repo_entries(repos, direct) do
    for %{name: name, mode: mode} <- repos do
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
        {row, sessions} ->
          %{entry | lane: "direct", branch: row.branch}
          |> with_tasks(sessions)
          |> active(row, sessions)

        nil ->
          entry
      end
    end
  end

  defp row_entry(%Workspace{type: "repo", lane: "direct"} = row, sessions, mode_of) do
    mode = mode_of.(row.repo)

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
      |> active(row, sessions)
    ]
  end

  defp row_entry(%Workspace{type: "repo"} = row, sessions, mode_of) do
    mode = mode_of.(row.repo)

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
        branch: row.branch,
        kept: row.copy and not Workspaces.in_use?(row)
      })
      |> with_tasks(sessions)
      |> active(row, sessions)
    ]
  end

  defp row_entry(%Workspace{type: "named"} = row, sessions, _mode_of) do
    name = String.replace_prefix(row.vault_path || Path.basename(row.path), "workspaces/", "")

    [
      entry(%{id: "ws-" <> row.id, kind: :named, name: name, path: row.path})
      |> with_tasks(sessions)
      |> active(row, sessions)
    ]
  end

  defp row_entry(%Workspace{type: "scratch"} = row, sessions, _mode_of) do
    [
      entry(%{
        id: "ws-" <> row.id,
        kind: :scratch,
        name: fallback_name(sessions, row),
        path: row.path
      })
      |> with_tasks(sessions)
      |> active(row, sessions)
    ]
  end

  # A `none` workspace has no directory of its own; its task starts in a
  # private one, listed while it is there.
  defp row_entry(%Workspace{type: "none"} = row, [newest | _] = sessions, _mode_of) do
    path = Workspaces.private_dir(newest.id)

    if File.dir?(path) do
      [
        entry(%{id: "ws-" <> row.id, kind: :none, name: fallback_name(sessions, row), path: path})
        |> with_tasks(sessions)
        |> active(row, sessions)
      ]
    else
      []
    end
  end

  defp row_entry(_row, _sessions, _mode_of), do: []

  defp entry(fields) do
    Map.merge(
      %{
        repo: nil,
        mode: nil,
        default_lane: nil,
        lane: nil,
        branch: nil,
        task: nil,
        tasks: 0,
        children: [],
        active_at: nil,
        icon: nil,
        kept: false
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

  # When the workspace last saw activity: the latest change to any of its
  # sessions, or when the row was made if it has none.
  defp active(entry, row, []), do: %{entry | active_at: row.inserted_at}

  defp active(entry, _row, sessions),
    do: %{entry | active_at: sessions |> Enum.map(& &1.updated_at) |> latest_at()}

  defp latest_at(times),
    do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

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
          created_at: s.created_at,
          updated_at: s.updated_at
        }
    )
    |> Enum.group_by(& &1.workspace_id)
  end

  defp slug(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")
end
