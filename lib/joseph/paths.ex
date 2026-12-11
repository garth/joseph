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
  """

  @doc "The configured directory for `key`."
  def get(key) when key in [:runtime, :scratch, :workspaces, :files, :uploads, :config, :vault] do
    :joseph |> Application.fetch_env!(:paths) |> Keyword.fetch!(key)
  end

  @doc """
  A session's own directory under `key`, created if it does not exist. A
  runtime directory, and the runtime location that holds it, are for the
  server's user alone, since they hold what an agent's harness was
  started with and what it writes back, and the runtime location may be
  in the shared temporary directory.
  """
  def session_dir(:runtime, session_id) do
    # The location itself is closed first, so that a session's folder is
    # never open to others, not even between being made and being closed.
    # A location the server does not own, which is a mistake in the
    # configuration, keeps its mode, and each folder is still closed.
    root = get(:runtime)
    File.mkdir_p!(root)
    _ = File.chmod(root, 0o700)
    dir = Path.join(root, session_id)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  def session_dir(key, session_id) do
    dir = Path.join(get(key), session_id)
    File.mkdir_p!(dir)
    dir
  end
end
