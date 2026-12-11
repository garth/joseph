# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :joseph,
  ecto_repos: [Joseph.Repo],
  generators: [timestamp_type: :utc_datetime]

# Harness adapters by name. A session's `harness` must be one of these.
# runtime.exs adds `codex` when Codex is installed (see the comment there).
config :joseph, :harnesses, %{"claude-code" => Joseph.Harness.ClaudeCode}

# The `joseph` command as agents see it. Outside a release this is the
# development script; runtime.exs lets JOSEPH_CLI override it.
config :joseph, :cli, Path.expand("../bin/joseph", __DIR__)

# What a message may carry: the most bytes in one file, the most files in
# one message, and the types taken, which is :any or a list of extensions.
# runtime.exs lets JOSEPH_UPLOAD_MAX_MB, JOSEPH_UPLOAD_MAX_FILES and
# JOSEPH_UPLOAD_TYPES override them.
config :joseph, :uploads, max_file_size: 25 * 1024 * 1024, max_files: 10, accept: :any

# Configures the endpoint
config :joseph, JosephWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: JosephWeb.ErrorHTML, json: JosephWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Joseph.PubSub,
  live_view: [signing_salt: "X5W/93Yr"]

# Configure esbuild (the version is required)
# MIX_ESBUILD_PATH and MIX_TAILWIND_PATH name binaries to use in place of the
# ones Mix downloads, which a build with no network needs.
config :esbuild,
  version: "0.27.2",
  path: System.get_env("MIX_ESBUILD_PATH"),
  joseph: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  path: System.get_env("MIX_TAILWIND_PATH"),
  version_check: System.get_env("MIX_TAILWIND_PATH") == nil,
  joseph: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :session_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
