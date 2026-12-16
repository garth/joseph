defmodule Joseph.Workspaces.Icons do
  @moduledoc """
  The icons of projects: an optional picture for each listed repository
  and each named workspace, which the web app shows on the tasks that work
  there and in the workspaces overlay, in place of the generic icon.

  An icon belongs to the project, not to a workspace row: every worktree
  of a repository shows the repository's icon. It is kept in the
  `workspace_icons` table (`Joseph.Workspaces.Icon`), by the project's
  kind (`repo` or `named`) and name, as a copy of the bytes, so it never
  depends on what the checkout holds at the moment, and is served to
  logged-in browsers by `JosephWeb.WorkspaceIconController` at `url/3`.

  An icon comes in one of two ways:

    * Found: `detect/3` looks in the project for its own favicon
      (`Joseph.Workspaces.IconFinder`). `backfill/0` does so for every
      project that has no row yet, a little after the server starts, and
      `detect_later/2` for a named workspace when it is made. A project
      with no favicon keeps the generic icon, and is looked at again at
      the next start.
    * Chosen: Joseph's `set_workspace_icon` tool takes an image from a
      task's files area or one the user attached (`set/4`), or looks for
      the favicon again (`detect/3` with `force: true`).

  `clear/2` takes an icon away and leaves a `cleared` row, so that a
  favicon is not put back at the next start. Every icon is checked by
  `Joseph.Workspaces.IconImage` before it is kept. A change is broadcast
  on `subscribe/0`'s topic as `{:workspace_icon, kind, name}`.
  """

  import Ecto.Query

  alias Joseph.{Attachments, Repo, VerifiedFile, Workspaces}
  alias Joseph.Sessions.Session
  alias Joseph.Widgets.Images
  alias Joseph.Workspaces.{Icon, IconFinder, IconImage, Workspace}

  require Logger

  @topic "workspace_icons"
  @kinds ~w(repo named)

  @doc "Subscribes the calling process to changes of icons."
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "The kinds of project an icon may belong to."
  def kinds, do: @kinds

  @doc """
  The project a workspace belongs to, as `{kind, name}`: its repository,
  or the name of a named workspace. A scratch area or no workspace has
  none (`nil`).
  """
  def key(%Workspace{type: "repo", repo: repo}) when is_binary(repo), do: {"repo", repo}
  def key(%Workspace{type: "named", vault_path: "workspaces/" <> name}), do: {"named", name}
  def key(_workspace), do: nil

  @doc """
  The icons there are, without their bytes: a map of `{kind, name}` to the
  version, the start of the icon's SHA-256, which its address carries so
  that a new icon is fetched again.
  """
  def versions do
    Repo.all(
      from i in Icon,
        where: not is_nil(i.type),
        select: {i.kind, i.name, i.sha256}
    )
    |> Map.new(fn {kind, name, sha} -> {{kind, name}, version(sha)} end)
  end

  @doc """
  The address of the icon of the project a workspace belongs to, or `nil`
  when it has none. `versions` is what `versions/0` gave, so that a list
  reads them once.
  """
  def url_for(workspace, versions \\ nil)

  def url_for(workspace, versions) do
    with {kind, name} <- key(workspace),
         version when is_binary(version) <- Map.get(versions || versions(), {kind, name}) do
      url(kind, name, version)
    else
      _ -> nil
    end
  end

  @doc "The address the web app serves the icon of `{kind, name}` at, in its `version`."
  def url(kind, name, version) do
    path =
      name
      |> String.split("/")
      |> Enum.map_join("/", fn part -> URI.encode(part, &URI.char_unreserved?/1) end)

    "/workspace-icons/#{kind}/#{path}?v=#{version}"
  end

  @doc "The icon of `{kind, name}`, with its bytes, or `nil` when it has none."
  def get(kind, name) when is_binary(kind) and is_binary(name) do
    Repo.one(from i in Icon, where: i.kind == ^kind and i.name == ^name and not is_nil(i.type))
  end

  def get(_kind, _name), do: nil

  @doc "The row for `{kind, name}`, whatever its source, or `nil`."
  def row(kind, name), do: Repo.get_by(Icon, kind: kind, name: name)

  defp version(sha) when is_binary(sha), do: binary_part(sha, 0, min(16, byte_size(sha)))
  defp version(_sha), do: nil

  # Projects ----------------------------------------------------------------

  @doc """
  The project `name` names, of `kind` when one is given: `{:ok, {kind,
  name, root}}`, with `root` the folder to look for its favicon in, or
  `{:error, reason}`. A listed repository's root is its listed checkout,
  and a named workspace's its folder. A name that is both a repository
  and a named workspace needs its kind.
  """
  def project(name, kind \\ nil)

  def project(name, kind) when is_binary(name) and kind in [nil | @kinds] do
    name = String.trim(name)

    found =
      [
        if(kind in [nil, "repo"], do: repo_project(name)),
        if(kind in [nil, "named"], do: named_project(name))
      ]
      |> Enum.reject(&is_nil/1)

    case found do
      [one] -> {:ok, one}
      [] -> {:error, {:no_project, name}}
      _ -> {:error, {:ambiguous_project, name}}
    end
  end

  def project(_name, _kind), do: {:error, :invalid_project}

  defp repo_project(name) do
    if path = Workspaces.repo_path(name), do: {"repo", name, path}
  end

  defp named_project(name) do
    vault_path = "workspaces/" <> name

    case Repo.one(
           from w in Workspace,
             where: w.type == "named" and w.vault_path == ^vault_path and is_nil(w.removed_at),
             limit: 1
         ) do
      %Workspace{path: path} -> {"named", name, path}
      nil -> nil
    end
  end

  @doc "Every project there is, as `project/2` gives each."
  def projects do
    repos = for %{name: name} <- Workspaces.repos(), p = repo_project(name), do: p

    named =
      Repo.all(
        from w in Workspace,
          where: w.type == "named" and is_nil(w.removed_at),
          order_by: w.inserted_at
      )
      |> Enum.flat_map(fn
        %Workspace{vault_path: "workspaces/" <> name, path: path} -> [{"named", name, path}]
        _ -> []
      end)

    Enum.uniq_by(repos ++ named, fn {kind, name, _} -> {kind, name} end)
  end

  # Changes -------------------------------------------------------------------

  @doc """
  Makes `bytes` the icon of `{kind, name}`, chosen by the user, once
  `Joseph.Workspaces.IconImage` has passed them. `origin` says where they
  came from. Returns `{:ok, icon}` or `{:error, reason}`.
  """
  def set(kind, name, bytes, origin) do
    with {:ok, image} <- checked(bytes), do: put(kind, name, image, "chosen", origin)
  end

  @doc """
  Takes the icon of `{kind, name}` away, so that the generic icon is
  shown and no favicon is put back. Returns `{:ok, row}`.
  """
  def clear(kind, name) do
    upsert(%{
      kind: kind,
      name: name,
      type: nil,
      data: nil,
      width: nil,
      height: nil,
      sha256: nil,
      source: "cleared",
      origin: nil
    })
  end

  @doc """
  Looks in the project at `root` for its favicon and makes it the icon of
  `{kind, name}`. Without `force: true` it does nothing to a project that
  has a row already: an icon found before, one the user chose, or none by
  the user's choice (`{:ok, :kept}`). Returns `{:ok, icon}`, `{:ok,
  :kept}` or `{:error, :not_found}`.
  """
  def detect(kind, name, root, opts \\ []) do
    if not Keyword.get(opts, :force, false) and row(kind, name) do
      {:ok, :kept}
    else
      case IconFinder.find(root) do
        {:ok, image} -> put(kind, name, image, "detected", image.origin)
        :none -> {:error, :not_found}
      end
    end
  end

  @doc """
  Looks for the favicon of every project that has no row yet. Returns the
  `{kind, name}` of those it found one for.
  """
  def backfill do
    for {kind, name, root} <- projects(),
        is_nil(row(kind, name)),
        match?({:ok, %Icon{}}, safely(fn -> detect(kind, name, root) end)),
        do: {kind, name}
  end

  @doc """
  Looks for the favicon of the named workspace `name` in a process of its
  own, as `config :joseph, :workspace_icons, detect:` says: `:async` (the
  default), `:inline` (tests that are about it) or `false` (nothing).
  """
  def detect_later(kind, name) do
    case setting(:detect, :async) do
      false ->
        :ok

      :inline ->
        detect_project(kind, name)
        :ok

      _async ->
        Task.Supervisor.start_child(Joseph.Workspaces.IconSupervisor, fn ->
          detect_project(kind, name)
        end)

        :ok
    end
  end

  defp detect_project(kind, name) do
    with {:ok, {^kind, ^name, root}} <- project(name, kind),
         do: safely(fn -> detect(kind, name, root) end)
  end

  @doc "A setting under `config :joseph, :workspace_icons`."
  def setting(key, default),
    do: :joseph |> Application.get_env(:workspace_icons, []) |> Keyword.get(key, default)

  defp safely(fun) do
    fun.()
  rescue
    error ->
      Logger.warning("Looking for a workspace icon failed: " <> Exception.message(error))
      {:error, :failed}
  end

  defp checked(bytes) do
    case IconImage.check(bytes) do
      {:ok, image} -> {:ok, image}
      {:error, text} -> {:error, {:invalid_icon, text}}
    end
  end

  defp put(kind, name, image, source, origin) do
    upsert(%{
      kind: kind,
      name: name,
      type: image.type,
      data: image.data,
      width: image.width,
      height: image.height,
      sha256: Images.digest(image.data),
      source: source,
      origin: origin && String.slice(origin, 0, 500)
    })
  end

  defp upsert(attrs) when attrs.kind in @kinds and is_binary(attrs.name) do
    now = DateTime.utc_now()

    result =
      Repo.insert(
        struct(Icon, Map.merge(attrs, %{inserted_at: now, updated_at: now})),
        on_conflict: {:replace, ~w(type data width height sha256 source origin updated_at)a},
        conflict_target: [:kind, :name],
        returning: true
      )

    with {:ok, icon} <- result do
      Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:workspace_icon, icon.kind, icon.name})
      {:ok, icon}
    end
  end

  # Sources ------------------------------------------------------------------

  @doc """
  Reads the bytes of an image that Joseph names: `image`, the address of
  a file in a task's files area (`/files/<task id>/<path>`), or
  `attachment`, the id of a file the user attached to a message to
  `caller`. Returns `{:ok, bytes, origin}` or `{:error, reason}`.
  """
  def read_source(caller, image, attachment)

  def read_source(_caller, image, nil) when is_binary(image) do
    case Images.read_source(image, :any, max_image_bytes: IconImage.max_bytes()) do
      {:ok, bytes} -> {:ok, bytes, image}
      {:error, text} when is_binary(text) -> {:error, {:invalid_icon, text}}
      {:error, _other} -> {:error, {:invalid_icon, "the file cannot be read"}}
    end
  end

  def read_source(%Session{} = caller, nil, attachment) when is_binary(attachment) do
    with {:ok, [found]} <- Attachments.fetch_for(caller, [attachment]) do
      case VerifiedFile.read_whole(
             Path.join(Attachments.root(), found.id),
             [found.stored_name],
             IconImage.max_bytes()
           ) do
        {:ok, bytes} ->
          {:ok, bytes, "attachment " <> found.name}

        {:error, {:too_large, _size}} ->
          {:error,
           {:invalid_icon,
            "the file is over the limit of #{IconImage.max_bytes()} bytes for an icon"}}

        {:error, _reason} ->
          {:error, {:invalid_icon, "the attached file cannot be read"}}
      end
    end
  end

  def read_source(_caller, _image, _attachment), do: {:error, :one_source}
end
