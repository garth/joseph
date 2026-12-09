import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :joseph, Joseph.Repo,
  database: Path.expand("../joseph_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# Tests use a fake harness, and keep their files and tmux server apart from
# a development server on the same machine.
config :joseph, :harnesses, %{"claude-code" => Joseph.Harness.Fake}

config :joseph, :paths,
  runtime: Path.join(System.tmp_dir!(), "joseph-test/sessions"),
  scratch: Path.join(System.tmp_dir!(), "joseph-test/scratch"),
  workspaces: Path.join(System.tmp_dir!(), "joseph-test/workspaces"),
  files: Path.join(System.tmp_dir!(), "joseph-test/files"),
  config: Path.join(System.tmp_dir!(), "joseph-test/config"),
  vault: Path.join(System.tmp_dir!(), "joseph-test/vault")

# Tests call the sweep and the check on an agent themselves.
config :joseph, :agent_check_interval, nil
config :joseph, :coordinator, autostart: false
config :joseph, :push_notifier, false
config :joseph, :push_req_options, plug: {Req.Test, Joseph.Push}

# Enough work to test with, without slowing every test down.
config :joseph, :password_iterations, 1_000
config :joseph, :workspaces, sweep_interval: nil

# Tests read the schedule files when they choose to, and fire the
# schedules themselves.
config :joseph, :schedules, poll_interval: nil, tick: nil

# Tests never ask GitHub for a pull request. The test of the lookup puts a
# script of its own here.
config :joseph, :gh, false

config :joseph, Joseph.Harness.Tmux, socket: "joseph-test"

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :joseph, JosephWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "xfM6fDXzZCtZUHmcHFx+AipmO3aFXc4YYT3WFhKPYtOzwvrO9OIDRQ5C9NapxLuj",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# A worker that stops without a report is left alone, and no session is
# checked for a stall, except in the tests of those two.
config :joseph, :unreported_stop_grace, nil
config :joseph, :stall_after, nil
