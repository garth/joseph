import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :joseph, Joseph.Repo,
  database: Path.expand("../joseph_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox,
  # A test and the processes it starts share one connection and take
  # turns. On a busy machine a turn can be longer than the 50 ms the pool
  # allows by default before it gives up on a request.
  queue_target: 5_000,
  queue_interval: 10_000

# Every run of the tests has a temporary folder and a tmux server of its
# own, named after the operating system's process. Two runs at once on one
# machine, from two checkouts, would otherwise share them: the tests name
# their files by a counter that starts the same in every run, so each run
# would write over the other's files and delete them. The folder and the
# tmux server go when the run ends.
test_run = "joseph-test-#{System.pid()}"

unless System.get_env("JOSEPH_TEST_RUN") == test_run do
  tmp = Path.join(System.tmp_dir!(), test_run)
  File.mkdir_p!(tmp)
  System.put_env("TMPDIR", tmp)
  System.put_env("JOSEPH_TEST_RUN", test_run)

  System.at_exit(fn _ ->
    if tmux = System.find_executable("tmux"),
      do: System.cmd(tmux, ["-L", test_run, "kill-server"], stderr_to_stdout: true)

    # tmux leaves the file of its socket behind, in a folder named after
    # the user's number.
    %File.Stat{uid: uid} = File.stat!(tmp)
    File.rm(Path.join([System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid}", test_run]))
    File.rm_rf(tmp)
  end)
end

# Tests use a fake harness, and keep their files and tmux server apart from
# a development server on the same machine.
config :joseph, :harnesses, %{"claude-code" => Joseph.Harness.Fake}

config :joseph, :paths,
  runtime: Path.join(System.tmp_dir!(), "joseph-test/sessions"),
  scratch: Path.join(System.tmp_dir!(), "joseph-test/scratch"),
  workspaces: Path.join(System.tmp_dir!(), "joseph-test/workspaces"),
  files: Path.join(System.tmp_dir!(), "joseph-test/files"),
  uploads: Path.join(System.tmp_dir!(), "joseph-test/uploads"),
  config: Path.join(System.tmp_dir!(), "joseph-test/config"),
  vault: Path.join(System.tmp_dir!(), "joseph-test/vault"),
  sandboxes: Path.join(System.tmp_dir!(), "joseph-test/sandboxes")

# Tests call the sweep and the check on an agent themselves.
# Most tests run git without a sandbox; those that need one set it.
config :joseph, :warn_without_git_jail, false
config :joseph, :agent_check_interval, nil
config :joseph, :coordinator, autostart: false
config :joseph, :push_notifier, false

# The tailnet as the tests have it, in place of asking `tailscale`
# (Joseph.Phone.Tailnet): a phone, and nodes that are not one.
config :joseph, :tailnet_nodes, [
  %{name: "pixel", os: "android", addresses: ["100.99.0.5", "fd7a:115c:a1e0::99:5"]},
  %{name: "tablet", os: "android", addresses: ["100.99.0.6"]},
  %{name: "laptop", os: "macOS", addresses: ["100.99.0.3", "fd7a:115c:a1e0::99:3"]},
  %{name: "iphone", os: "iOS", addresses: ["100.99.0.2"]}
]

config :joseph, :push_req_options, plug: {Req.Test, Joseph.Push}
# The tests' push services are not in the DNS (test/support/push_hosts.ex).
config :joseph, :push_resolver, &Joseph.PushHosts.resolve/1

# Enough work to test with, without slowing every test down.
config :joseph, :password_iterations, 1_000
config :joseph, :workspaces, sweep_interval: nil

# Tests mask the history themselves, with Joseph.History.Masks.sweep/1.
config :joseph, :history_masker, false

# Most tests expect an archive to remove the files at once, as it did
# before the grace period, and to have done so when archive/2 returns. The
# tests of the grace period choose their own number of days, and nothing
# looks at the disk's free space unless a test asks.
config :joseph, :archive, keep_days: 0, clean_up: :inline, low_disk_percent: nil

# A test clicks archive and unarchive on one card in quick succession,
# which the dashboard otherwise takes as a double tap.
config :joseph, :card_action_bounce_ms, 0

# An overlay hears a broadcast at once, by itself, rather than in a batch
# a little later (JosephWeb.OverlayFeed).
config :joseph, :overlay_feed, flush_ms: 0

# Tests read the schedule files when they choose to, and fire the
# schedules themselves.
config :joseph, :schedules, poll_interval: nil, tick: nil

# The subscriptions' folder is read when a test asks, and there is no
# broker: tests start their own connection.
config :joseph, :subscriptions, poll_interval: nil

# Tests look for workspace icons themselves (Joseph.Workspaces.Icons).
config :joseph, :workspace_icons, backfill: nil, detect: false

# Tests check widgets for stale data themselves (Joseph.Widgets.Stale.check/1).
config :joseph, :widget_stale_check, nil

# Tests run the checks of the links between tasks themselves
# (Joseph.Messages.check/1).
config :joseph, :messages_watch, nil

# Nor is anything done behind a test's back about the tasks it closes
# (Joseph.Tasks.Endings.check/1).
config :joseph, :endings_watch, nil
# Tests look at the Needs you list themselves (Joseph.Needs.check/2).
config :joseph, :needs_watch, nil

# Tests revoke unused devices themselves (Joseph.Auth.revoke_unused/1).
config :joseph, :device_expiry, nil

# Tests make the passes over tasks that wait for a usage limit to reset
# themselves (Joseph.Tasks.Resets.run/1).
config :joseph, :limit_resume, tick: nil
# A test makes its tries at a copy one after the other.
config :joseph, :artefact_tries_apart, 0
config :joseph, :topic_settle_check, nil
config :joseph, :topic_backfill, check: nil

# Tests take server status samples themselves.
config :joseph, :server_status, interval: nil

# Tests never ask GitHub for a pull request. The test of the lookup puts a
# script of its own here.
config :joseph, :gh, false

# Tests read the usage sources themselves, and name a jq rather than look
# for one, so that an agent's settings do not depend on the machine.
# Anthropic's usage endpoint is a Req.Test stub.
config :joseph, :usage,
  interval: nil,
  jq: "/run/jq/bin/jq",
  req_options: [plug: {Req.Test, Joseph.Usage.ClaudeApi}]

# The time limit is longer than in use, for a machine busy with the tests.
config :joseph, Joseph.Harness.Tmux, socket: test_run, timeout: 10_000

# A file is opened by a helper process, which a busy machine can take more
# than a second (the limit in use) to start.
config :joseph, Joseph.VerifiedFile, open_timeout: 5_000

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

# Nor is a message that waits for a terminal reported.
config :joseph, :waiting_after, nil
# Nor is a worker reminded to write a progress note, except in those tests.
config :joseph, :progress_reminder_after, nil

# A crashed session process is started again after a few milliseconds,
# not seconds.
config :joseph, Joseph.Sessions.CrashBudget, backoff: [10, 20], retries: [10, 10]

# A conversation of Joseph's that cannot be ended is tried again at once.
config :joseph, Joseph.Coordinator, end_retry_ms: 1

# A task's report of its question is tried again after this, not 100 ms.
config :joseph, Joseph.Tasks, report_retry_ms: 1

# Dictation is off unless a test turns it on, and its requests to the
# engines go to Req.Test stubs.
config :joseph, :dictation,
  req_options: [plug: {Req.Test, Joseph.Dictation.Engines}, retry: false]

# Speech made on the server is off unless a test turns it on, and its
# requests to the service go to a Req.Test stub.
config :joseph, :speech, req_options: [plug: {Req.Test, Joseph.Speech.Engine}, retry: false]

# The quick lane is off unless a test turns it on, and its requests to
# the outside services (the weather, Anthropic's API) go to a Req.Test
# stub. Its requests to the local model go to the dictation stub above.
config :joseph, :quick_answers,
  req_options: [plug: {Req.Test, Joseph.QuickAnswers.Outside}, retry: false]
