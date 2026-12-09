# Tests tagged :tmux start real tmux sessions, and those tagged :node run
# the JavaScript tests in assets/test with node.
exclude =
  for {tag, program} <- [tmux: "tmux", node: "node"],
      System.find_executable(program) == nil,
      do: tag

# The test tagged :node runs the JavaScript tests in assets/test.
exclude = if System.find_executable("node"), do: exclude, else: [:node | exclude]

# A message a test waits for can take longer than ExUnit's 100 ms when the
# machine is busy. The wait ends when the message arrives, so a longer one
# costs a passing test nothing.
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)
Ecto.Adapters.SQL.Sandbox.mode(Joseph.Repo, :manual)
