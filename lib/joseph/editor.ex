defmodule Joseph.Editor do
  @moduledoc """
  VS Code in the browser, for looking through a workspace (issue #78).

  The editor is a server of its own, openvscode-server, that listens on a
  Unix socket and has no login: `config :joseph, :editor, socket:`
  (`JOSEPH_EDITOR_SOCKET`; `services.joseph.editor` in the NixOS module
  runs it and sets this). Without a socket there is no editor, and every
  address below answers 404. The web app is the only way in:
  `JosephWeb.EditorProxy` serves it under `base_path/0` to logged-in
  devices.

  This module decides which folders may be opened. A folder is allowed
  when all of these hold:

    * its path is written plainly: absolute, with no `.`, `..` or empty
      part, no control character, valid UTF-8;
    * it is a workspace the server knows, or a folder inside one: the
      directory of a `workspaces` row that has not been removed, the
      checkout of a repository listed under `config :joseph, :repos`, or
      the private directory of a task whose workspace is `none`;
    * that workspace is inside the workspaces location, the scratch
      location or the vault's `workspaces` folder (`roots/0`), or is a
      listed repository's own checkout, which the configuration names;
    * every part of the path below that location is a real directory, not
      a link. For a listed repository kept elsewhere that is the checkout
      itself and everything below it.

  The check is made when a link is followed and again when the editor's
  page is asked for. It is a rule about what the links and the page open:
  the editor's terminal is a shell as the server's user and its file
  picker reads whatever that user can, so the login is what keeps others
  out. The editor opens the folder by name after the check, so a
  directory swapped for a link later is not caught. The editor is another
  program and takes a path, so no checked handle can be given to it. Only
  a process that already runs as the server's user can make that swap
  (the locations and everything in them belong to that user), and such a
  process has no need of it.

  A logout restarts the editor (`Joseph.Editor.Guard`), because the
  editor keeps a terminal running after the browser that opened it has
  gone.
  """

  import Ecto.Query

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @base "/vscode"
  @id ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @types ~w(repo scratch named)
  # Longer than any real workspace path, short enough to bound the walk.
  @max_path 1024

  @doc "The path the editor is served under, with no slash at the end."
  def base_path, do: @base

  @doc "The editor's Unix socket, or `nil` when there is no editor."
  def socket do
    case Application.get_env(:joseph, :editor, [])[:socket] do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  @doc "Whether an editor is configured."
  def enabled?, do: socket() != nil

  @doc """
  The link that opens a workspace in the editor: `/code/<workspace id>`
  for `{:workspace, id}` or a `%Workspace{}`, `/code/repo/<name>` for
  `{:repo, name}`. It is an address of the web app, which checks the
  folder and redirects to the editor (`JosephWeb.EditorController`).
  """
  def link(%Workspace{id: id}), do: link({:workspace, id})
  def link({:workspace, id}) when is_binary(id), do: "/code/" <> id

  def link({:repo, name}) when is_binary(name),
    do: "/code/repo/" <> URI.encode(name, &URI.char_unreserved?/1)

  @doc """
  The link for an entry of `Joseph.Workspaces.Overview`, or `nil` for one
  that has none.
  """
  def link_for(%{kind: :repo, repo: name}) when is_binary(name), do: link({:repo, name})
  def link_for(%{id: "ws-" <> id}), do: link({:workspace, id})
  def link_for(_entry), do: nil

  @doc "The editor's own address with `folder` open."
  def address(folder) when is_binary(folder) do
    @base <> "/?folder=" <> URI.encode(folder, &(URI.char_unreserved?(&1) or &1 == ?/))
  end

  @doc """
  The folder a link names, checked: `{:ok, path}`, or `{:error, reason}`
  with `:not_found` (no such workspace or repository), `:removed` (the
  workspace's directory has been removed) or a reason of `check_folder/1`.
  """
  def resolve({:workspace, id}) when is_binary(id) do
    with true <- id =~ @id,
         %Workspace{} = workspace <- Workspaces.get(id) do
      case workspace do
        %Workspace{removed_at: removed} when removed != nil -> {:error, :removed}
        %Workspace{type: "none"} -> with nil <- private_dir(workspace), do: {:error, :not_found}
        %Workspace{type: type, path: path} when type in @types -> check_folder(path)
        _ -> {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  def resolve({:repo, name}) when is_binary(name) do
    case Workspaces.repo_path(name) do
      path when is_binary(path) -> check_folder(path)
      _ -> {:error, :not_found}
    end
  end

  def resolve(_target), do: {:error, :not_found}

  @doc """
  Checks a folder against the rules in the moduledoc: `{:ok, folder}`, or
  `{:error, reason}` with `:invalid_path` (not written plainly),
  `:unknown` (no workspace the server knows holds it), `:outside` (that
  workspace is in none of the allowed locations) or `:not_a_directory`
  (a part of the path is missing, is a link, or is not a directory).
  """
  def check_folder(folder) when is_binary(folder) do
    with {:ok, parts} <- parts(folder),
         {:ok, base} <- known(ancestors(parts)),
         {:ok, root} <- root_of(base),
         :ok <- real_directories(root, folder) do
      {:ok, folder}
    end
  end

  def check_folder(_folder), do: {:error, :invalid_path}

  @doc """
  The locations a workspace may be in: the workspaces location, the
  scratch location and the vault's `workspaces` folder.
  """
  def roots do
    [Paths.get(:workspaces), Paths.get(:scratch), Path.join(Paths.get(:vault), "workspaces")]
  end

  # The parts of a path written plainly, or an error. What comes back
  # joins to exactly the text that came in, so the editor and this module
  # cannot read it differently.
  defp parts("/" <> rest = folder) when byte_size(folder) <= @max_path do
    parts = String.split(rest, "/")

    if String.valid?(folder) and not (folder =~ ~r/[\x00-\x1f\x7f]/) and
         Enum.all?(parts, &(&1 not in ["", ".", ".."])),
       do: {:ok, parts},
       else: {:error, :invalid_path}
  end

  defp parts(_folder), do: {:error, :invalid_path}

  # The path and every folder above it, longest first.
  defp ancestors(parts) do
    parts
    |> Enum.scan("", &(&2 <> "/" <> &1))
    |> Enum.reverse()
  end

  # The workspace that is the folder or holds it: the longest of the
  # paths that is a listed repository's checkout, a live row's directory
  # or the private directory of a task with no workspace.
  defp known(paths) do
    listed = for %{name: name} <- Workspaces.repos(), path = Workspaces.repo_path(name), do: path

    rows =
      Repo.all(
        from w in Workspace,
          where: w.path in ^paths and is_nil(w.removed_at) and w.type in @types,
          select: w.path
      )

    known = MapSet.new(listed ++ rows ++ private(paths))

    case Enum.find(paths, &MapSet.member?(known, &1)) do
      nil -> {:error, :unknown}
      base -> {:ok, base}
    end
  end

  # Of `paths`, the private directories of tasks whose workspace is
  # `none`: `<scratch>/<session id>`.
  defp private(paths) do
    scratch = String.trim_trailing(Paths.get(:scratch), "/")

    ids =
      for path <- paths,
          Path.dirname(path) == scratch,
          id = Path.basename(path),
          id =~ @id,
          do: id

    case ids do
      [] ->
        []

      ids ->
        Repo.all(
          from s in Session,
            join: w in Workspace,
            on: w.id == s.workspace_id,
            where: s.id in ^ids and w.type == "none" and is_nil(w.removed_at),
            select: s.id
        )
        |> Enum.map(&Workspaces.private_dir/1)
    end
  end

  # The private directory of the newest task that used a `none` workspace.
  defp private_dir(%Workspace{id: id}) do
    newest =
      Repo.one(
        from s in Session,
          where: s.workspace_id == ^id,
          order_by: [desc: s.created_at, desc: s.id],
          limit: 1,
          select: s.id
      )

    with id when is_binary(id) <- newest, do: check_folder(Workspaces.private_dir(id))
  end

  # The location that holds the workspace: one of `roots/0`, strictly
  # above it, or the workspace itself when it is a listed repository's
  # checkout, which may be anywhere.
  defp root_of(base) do
    inside = Enum.find(roots(), &String.starts_with?(base, String.trim_trailing(&1, "/") <> "/"))
    listed? = Enum.any?(Workspaces.repos(), &(Workspaces.repo_path(&1.name) == base))

    cond do
      inside -> {:ok, String.trim_trailing(inside, "/")}
      listed? -> {:ok, base}
      true -> {:error, :outside}
    end
  end

  # A location (`roots/0`) is as the configuration names it, and may be a
  # link. Everything below it, down to the folder, must be a directory
  # and not a link. A listed repository kept outside every location is
  # its own root, and then the checkout itself must be a directory and
  # not a link too: only what is above it is as the configuration names it.
  defp real_directories(root, folder) do
    below =
      folder
      |> String.replace_prefix(root, "")
      |> String.split("/", trim: true)
      |> Enum.scan(root, &(&2 <> "/" <> &1))

    location? = root in Enum.map(roots(), &String.trim_trailing(&1, "/"))

    with true <- if(location?, do: File.dir?(root), else: real_directory?(root)),
         true <- Enum.all?(below, &real_directory?/1) do
      :ok
    else
      _ -> {:error, :not_a_directory}
    end
  end

  defp real_directory?(path) do
    match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
  end
end
