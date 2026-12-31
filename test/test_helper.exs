# Tests tagged :tmux start real tmux sessions, those tagged :node run
# the JavaScript tests in assets/test with node, and those tagged :jq run
# Claude Code's status line command, which needs jq. Those tagged
# :node_script run a script that needs node on a folder of their own, so
# GitHub's test jobs, which leave :node to a job of its own, still run
# them. Those tagged :claude_code run the installed Claude Code against a
# stand-in for its API, and GitHub has none, so they run on a developer's
# machine. Those tagged :open_code do the same with the installed OpenCode.
# Those tagged :bwrap run git in bubblewrap. Those tagged :whisper
# send recordings to a real whisper-server, and run only when
# JOSEPH_TEST_WHISPER_URL names one (test/joseph/dictation/live_test.exs).
exclude =
  for {tag, program} <- [
        tmux: "tmux",
        node: "node",
        node_script: "node",
        jq: "jq",
        bwrap: "bwrap",
        claude_code: "claude",
        claude_code: "node",
        claude_code: "tmux",
        open_code: "opencode",
        open_code: "tmux"
      ],
      System.find_executable(program) == nil,
      do: tag

exclude = if System.get_env("JOSEPH_TEST_WHISPER_URL"), do: exclude, else: [:whisper | exclude]

# A message a test waits for can take longer than ExUnit's 100 ms when the
# machine is busy. The wait ends when the message arrives, so a longer one
# costs a passing test nothing.
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)
Ecto.Adapters.SQL.Sandbox.mode(Joseph.Repo, :manual)
