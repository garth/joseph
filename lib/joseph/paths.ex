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
  runtime directory is for the server's user alone, since it holds what an
  agent's harness was started with and what it writes back, and the
  runtime location may be in the shared temporary directory.
  """
  def session_dir(key, session_id) do
    dir = Path.join(get(key), session_id)
    File.mkdir_p!(dir)
    if key == :runtime, do: File.chmod!(dir, 0o700)
    dir
  end
end
