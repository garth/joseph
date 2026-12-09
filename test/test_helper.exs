# Tests tagged :tmux start real tmux sessions.
exclude = if System.find_executable("tmux"), do: [], else: [:tmux]

# A message a test waits for can take longer than ExUnit's 100 ms when the
# machine is busy. The wait ends when the message arrives, so a longer one
# costs a passing test nothing.
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)
Ecto.Adapters.SQL.Sandbox.mode(Joseph.Repo, :manual)
