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
  workspaces: Path.join(System.tmp_dir!(), "joseph-test/workspaces")

# Tests call the sweep themselves.
config :joseph, :workspaces, sweep_interval: nil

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
