defmodule Joseph.Paths do
  @moduledoc """
  The configured data locations, set under `config :joseph, :paths`.

    * `:runtime` holds per-session files the server writes for a harness,
      such as its MCP configuration. Nothing in it needs to outlive a reboot.
    * `:scratch` holds the scratch areas of tasks.
    * `:workspaces` holds the git worktrees of tasks that work on a
      repository.
    * `:files` holds each session's files area: what its agent wants the
      user to be able to open. The web app serves it (`Joseph.Files`).
    * `:uploads` holds the files the user attached to messages, each in a
      folder of its own (`Joseph.Attachments`). It is apart from every
      workspace.
    * `:config` holds the runtime configuration, which so far is the
      `AGENTS.md` that holds Joseph's policy. The server only reads it.
    * `:vault` holds what is worth keeping: named workspaces, artefacts,
      schedules and the like, each in a folder of its own (`Joseph.Vault`).
    * `:sandboxes` holds the home folder of each task that runs in the
      sandbox (`Joseph.Sandbox`). It is apart from every other location,
      and nothing in it is worth keeping once the task is archived.
  """

  @doc "The configured directory for `key`."
  def get(key)
      when key in [:runtime, :scratch, :workspaces, :files, :uploads, :config, :vault, :sandboxes] do
    :joseph |> Application.fetch_env!(:paths) |> Keyword.fetch!(key)
  end

  @doc """
  A session's own directory under `key`, created if it does not exist. A
  runtime directory, and the runtime location, are for the server's user
  alone (0700): they hold what a harness was started with and what it
  writes back, such as the plan's usage, and the location may be in the
  shared temporary directory. A runtime directory is made and checked by
  `private_dir/1`, and one that fails its check raises `File.Error`.
  """
  def session_dir(:runtime, session_id) do
    case private_dir(Path.join(get(:runtime), session_id)) do
      {:ok, dir} -> dir
      {:error, reason} -> raise File.Error, reason: reason, action: "use", path: get(:runtime)
    end
  end

  def session_dir(key, session_id) do
    dir = Path.join(get(key), session_id)
    File.mkdir_p!(dir)
    dir
  end

  @doc """
  Makes `dir` and its parent, the runtime location, for the server's user
  alone (0700), and checks that nobody else can change what is in them:
  `{:ok, dir}`, or `{:error, reason}` with a message that says what is
  wrong.

  The runtime location may be in the shared temporary folder, where
  another user can make a folder of the same name first, or swap a folder
  of the server's for one of their own. So the check fails closed. Every
  folder from `/` down to `dir` must be a real folder, not a symbolic
  link. The location and `dir` must belong to the server's user and be
  closed to everyone else. Each folder above them must belong to that
  user or to root, and one that others may write to must be sticky and
  belong to root, as `/tmp` is, so that nobody else can rename what is
  in it. A symbolic link above the location that belongs to root, such as
  a system's `/var/run`, is followed and its target checked the same way.
  """
  def private_dir(dir) do
    dir = Path.expand(dir)
    root = Path.dirname(dir)

    with :ok <- ancestors(Path.dirname(root), uid()),
         :ok <- own(root),
         :ok <- own(dir) do
      {:ok, dir}
    end
  end

  @doc """
  As `private_dir/1`, for a folder whose parent is not the server's to
  close, such as one the operator named: the parent is only checked, as
  each folder above it is.
  """
  def own_dir(dir) do
    dir = Path.expand(dir)

    with :ok <- ancestors(Path.dirname(dir), uid()),
         :ok <- own(dir),
         do: {:ok, dir}
  end

  # Makes a folder the server's user alone may open, or checks one that is
  # there: it must be a folder, not a link, and belong to that user.
  defp own(path) do
    with :ok <- mkdir(path),
         {:ok, %File.Stat{type: :directory, uid: uid}} <- File.lstat(path),
         true <- uid == uid() || {:error, "#{path} belongs to another user"},
         :ok <- File.chmod(path, 0o700),
         {:ok, %File.Stat{type: :directory, uid: ^uid, mode: mode}} <- File.lstat(path),
         0 <- Bitwise.band(mode, 0o077) do
      :ok
    else
      {:ok, %File.Stat{type: :symlink}} -> {:error, "#{path} is a symbolic link"}
      {:ok, %File.Stat{}} -> {:error, "#{path} is not a folder only the server's user can open"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "#{path}: #{:file.format_error(reason)}"}
      _ -> {:error, "#{path} is not a folder only the server's user can open"}
    end
  end

  defp mkdir(path) do
    case File.mkdir(path) do
      :ok -> :ok
      {:error, :eexist} -> :ok
      {:error, :enoent} -> {:error, "#{Path.dirname(path)} does not exist"}
      {:error, reason} -> {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  # Every folder from / down to `path`, which is made if it is missing.
  defp ancestors(path, uid, links \\ 0) do
    path
    |> Path.split()
    |> Enum.reduce_while({:ok, nil}, fn part, {:ok, above} ->
      here = if above, do: Path.join(above, part), else: part

      case ancestor(here, uid) do
        :ok -> {:cont, {:ok, here}}
        {:link, target} -> {:halt, {:link, here, target}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _} ->
        :ok

      {:link, here, target} when links < 8 ->
        resolved = Path.expand(target, Path.dirname(here))

        next =
          if here == path, do: resolved, else: Path.join(resolved, Path.relative_to(path, here))

        ancestors(next, uid, links + 1)

      {:link, here, _} ->
        {:error, "#{here} leads through too many symbolic links"}

      error ->
        error
    end
  end

  defp ancestor(path, uid) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink, uid: 0}} ->
        case File.read_link(path) do
          {:ok, target} -> {:link, target}
          {:error, _} -> {:error, "#{path} could not be read"}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, "#{path} is a symbolic link that root does not own"}

      {:ok, %File.Stat{type: :directory, uid: owner, mode: mode}} ->
        cond do
          owner not in [0, uid] ->
            {:error, "#{path} belongs to another user"}

          Bitwise.band(mode, 0o022) == 0 ->
            :ok

          owner == 0 and Bitwise.band(mode, 0o1000) != 0 ->
            :ok

          true ->
            {:error, "others can write to #{path}"}
        end

      {:ok, %File.Stat{}} ->
        {:error, "#{path} is not a folder"}

      {:error, :enoent} ->
        case own(path) do
          :ok -> :ok
          error -> error
        end

      {:error, reason} ->
        {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  # The user the server runs as.
  defp uid do
    case :persistent_term.get({__MODULE__, :uid}, nil) do
      nil ->
        uid = read_uid()
        :persistent_term.put({__MODULE__, :uid}, uid)
        uid

      uid ->
        uid
    end
  end

  defp read_uid do
    case File.stat("/proc/self") do
      {:ok, %File.Stat{uid: uid}} ->
        uid

      _ ->
        {out, 0} = System.cmd("id", ["-u"], env: Joseph.ServerEnv.child())
        out |> String.trim() |> String.to_integer()
    end
  end
end
