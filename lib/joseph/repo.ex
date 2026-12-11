defmodule Joseph.Repo do
  use Ecto.Repo,
    otp_app: :joseph,
    adapter: Ecto.Adapters.SQLite3

  # Many processes write to the one database file: session servers, the
  # dispatcher, the scheduler, LiveViews, auth. SQLite's default deferred
  # transaction starts as a reader and has to upgrade to a writer at its
  # first write, and when another connection has written in between, that
  # upgrade fails at once with "database is locked", whatever the busy
  # timeout. An immediate transaction takes the write lock at BEGIN, where
  # the busy timeout does apply, so it waits its turn. Because writes now
  # wait for the lock where they used to fail, the timeout is longer than
  # exqlite's 2 seconds. Keep transactions free of slow work (git, tmux,
  # calls to other processes): each one holds the write lock throughout.
  #
  # The test sandbox opens its own transaction in deferred mode, so this
  # only changes transactions outside it. Configuration may override both.
  @impl true
  def init(_context, config) do
    {:ok,
     config
     |> Keyword.put_new(:default_transaction_mode, :immediate)
     |> Keyword.put_new(:busy_timeout, 5_000)}
  end
end
