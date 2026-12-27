defmodule Joseph.SlowTmux do
  @moduledoc """
  A `tmux` for tests that is slow at one command, once: the real tmux
  behind a script. `slow/3` names the command and says whether tmux is
  held up `"before"` it is asked, so that it does nothing, or `"after"` it
  has done it, so that only the answer is missing. Either way the answer
  takes far longer than any limit a test sets.
  """

  @doc "Writes the script in `dir`, and returns its path."
  def write!(dir) do
    path = Path.join(dir, "tmux")

    # The command can stand anywhere on the line: one line can hold several
    # commands, each after a `;`.
    File.write!(path, """
    #!/bin/sh
    when=
    for arg; do
      slow="${0%/*}/slow-$arg"
      if [ -f "$slow" ]; then read -r when < "$slow"; rm "$slow"; break; fi
    done
    [ "$when" = before ] && exec sleep 30
    "#{System.find_executable("tmux")}" "$@"
    status=$?
    [ "$when" = after ] && exec sleep 30
    exit $status
    """)

    File.chmod!(path, 0o755)
    path
  end

  @doc "Makes the next `command`, such as `new-session`, slow."
  def slow(dir, command, at) when at in ["before", "after"],
    do: File.write!(Path.join(dir, "slow-" <> command), at)

  @doc "Whether the slow `command` has been asked for."
  def asked?(dir, command), do: not File.exists?(Path.join(dir, "slow-" <> command))
end
