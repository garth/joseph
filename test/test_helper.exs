# Tests tagged :tmux start real tmux sessions, and those tagged :node run
# the JavaScript tests in assets/test with node. Those tagged :whisper
# send recordings to a real whisper-server, and run only when
# JOSEPH_TEST_WHISPER_URL names one (test/joseph/dictation/live_test.exs).
exclude =
  for {tag, program} <- [tmux: "tmux", node: "node"],
      System.find_executable(program) == nil,
      do: tag

exclude = if System.get_env("JOSEPH_TEST_WHISPER_URL"), do: exclude, else: [:whisper | exclude]

# A message a test waits for can take longer than ExUnit's 100 ms when the
# machine is busy. The wait ends when the message arrives, so a longer one
# costs a passing test nothing.
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)
Ecto.Adapters.SQL.Sandbox.mode(Joseph.Repo, :manual)
