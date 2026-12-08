import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/joseph start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :joseph, JosephWeb.Endpoint, server: true
end

# The Unix socket that `joseph mcp` bridges connect to. Tests start their own
# listener, and dev uses a different directory so that it can run beside an
# installed service.
if config_env() != :test do
  runtime_dir = System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!()
  socket_dir = if config_env() == :prod, do: "joseph", else: "joseph-#{config_env()}"

  config :joseph, Joseph.MCP,
    socket:
      System.get_env("JOSEPH_MCP_SOCKET") || Path.join([runtime_dir, socket_dir, "mcp.sock"])
end

# Data locations. JOSEPH_RUNTIME_DIR holds per-session files for harnesses,
# JOSEPH_SCRATCH_DIR holds scratch areas and JOSEPH_WORKSPACES_DIR holds git
# worktrees.
#
# JOSEPH_REPOS lists the repositories tasks may work on, as name=path pairs
# separated by colons: albaticket=/srv/git/albaticket:joseph=/srv/git/joseph
if config_env() != :test do
  name = if config_env() == :prod, do: "joseph", else: "joseph-#{config_env()}"
  runtime_dir = System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!()
  data_dir = System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share")

  config :joseph, :paths,
    runtime: System.get_env("JOSEPH_RUNTIME_DIR") || Path.join([runtime_dir, name, "sessions"]),
    scratch: System.get_env("JOSEPH_SCRATCH_DIR") || Path.join([data_dir, name, "scratch"]),
    workspaces:
      System.get_env("JOSEPH_WORKSPACES_DIR") || Path.join([data_dir, name, "workspaces"])

  if repos = System.get_env("JOSEPH_REPOS") do
    config :joseph,
           :repos,
           for(
             pair <- String.split(repos, ":", trim: true),
             [name, path] <- [String.split(pair, "=", parts: 2)],
             into: %{},
             do: {name, Path.expand(path)}
           )
  end

  if cli = System.get_env("JOSEPH_CLI"), do: config(:joseph, :cli, cli)
end

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /etc/joseph/joseph.db
      """

  config :joseph, Joseph.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"
  port = String.to_integer(System.get_env("PORT") || "4000")

  config :joseph, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :joseph, JosephWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: port
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :joseph, JosephWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :joseph, JosephWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
