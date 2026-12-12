defmodule Joseph.Harness.TmuxProbeTest do
  # What tmux's answer to `has-session` says about an agent's session.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Tmux

  test "only tmux saying the session or its server is not there means gone" do
    assert Tmux.probe_result({:ok, ""}) == :alive

    for output <- [
          "can't find session: =joseph-1",
          "no server running on /tmp/tmux-1000/joseph",
          "error connecting to /tmp/tmux-1000/joseph (No such file or directory)",
          "error connecting to /tmp/tmux-1000/joseph (Connection refused)"
        ] do
      assert Tmux.probe_result({:error, {:tmux, output}}) == :gone, output
    end

    # tmux could not be asked: that says nothing about the agent.
    for reason <- [
          {:tmux, "error connecting to /tmp/tmux-1000/joseph (Permission denied)"},
          {:tmux, "server exited unexpectedly"},
          {:tmux, :enoent}
        ] do
      assert Tmux.probe_result({:error, reason}) == {:error, reason}
    end
  end
end
