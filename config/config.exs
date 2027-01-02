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
# runtime.exs adds `codex`, `copilot` and `opencode` when they are installed (see the
# comments there).
config :joseph, :harnesses, %{"claude-code" => Joseph.Harness.ClaudeCode}

# The `joseph` command as agents see it. Outside a release this is the
# development script; runtime.exs lets JOSEPH_CLI override it.
config :joseph, :cli, Path.expand("../bin/joseph", __DIR__)

# What a message may carry: the most bytes in one file, the most files in
# one message, and the types taken, which is :any or a list of extensions.
# runtime.exs lets JOSEPH_UPLOAD_MAX_MB, JOSEPH_UPLOAD_MAX_FILES and
# JOSEPH_UPLOAD_TYPES override them.
config :joseph, :uploads, max_file_size: 25 * 1024 * 1024, max_files: 10, accept: :any

# The largest Markdown file the document viewer renders. A bigger one is
# offered as it is, to open or download.
config :joseph, :documents, max_bytes: 1024 * 1024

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
#
# js/qr_decoder.js is a bundle of its own, which login_scan.js adds to the
# login page when the scanner opens there. js/editor_page.js is one too, for
# the editor's page, which has none of the app's scripts.
config :esbuild,
  version: "0.27.2",
  path: System.get_env("MIX_ESBUILD_PATH"),
  joseph: [
    args:
      ~w(js/app.js js/qr_decoder.js js/editor_page.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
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

# Erlang's os_mon reads the host's CPU, memory and disks for the OS Data
# page of LiveDashboard and the meters in the header (Joseph.ServerStatus).
# memsup looks at the system's memory alone and not at the largest Erlang
# process, which saves a walk over every process each minute. Disks are
# checked every 30 minutes, with `df`; a disk or the memory passing 80%
# logs one notice when it does and one when it drops back.
config :os_mon,
  start_cpu_sup: true,
  start_memsup: true,
  start_disksup: true,
  start_os_sup: false,
  memsup_system_only: true,
  memory_check_interval: 1,
  disk_space_check_interval: 30

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Parameters whose names hold one of these are left out of the logs. The
# first two are Phoenix's own; `code` is the login code's name, and
# `heard` and `meant` are the words of a dictation that the user put right
# (`dictation_learn`), which LiveView would log at debug level.
config :phoenix, :filter_parameters, ["password", "token", "code", "heard", "meant"]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
