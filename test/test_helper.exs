# Tests tagged :tmux start real tmux sessions.
exclude = if System.find_executable("tmux"), do: [], else: [:tmux]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(Joseph.Repo, :manual)
