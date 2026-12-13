defmodule Joseph.Harness.TmuxKillTest do
  # Stopping an agent in a real tmux session: `:ok` only once it has gone.
  use ExUnit.Case, async: true

  @moduletag :tmux

  alias Joseph.Harness.Tmux
  alias Joseph.Sessions.Session

  setup do
    session = %Session{id: Ecto.UUID.generate()}
    dir = Path.join(System.tmp_dir!(), "joseph-kill-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      Tmux.kill(session)
      File.rm_rf!(dir)
    end)

    %{session: session, dir: dir}
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("sh", ["-c", "kill -0 #{pid} 2>/dev/null"]))

  defp wait_for_file(path, tries \\ 100) do
    case File.read(path) do
      {:ok, text} when text != "" ->
        String.trim(text)

      _ when tries > 0 ->
        Process.sleep(20)
        wait_for_file(path, tries - 1)
    end
  end

  test "an agent that ignores the hangup is killed, and only then is it stopped", ctx do
    pid_file = Path.join(ctx.dir, "pid")
    script = "trap '' HUP; echo $$ > #{pid_file}; while :; do sleep 1; done"
    :ok = Tmux.start(ctx.session, ["sh", "-c", script], ctx.dir)
    pid = wait_for_file(pid_file)
    assert alive?(pid)

    assert Tmux.kill(ctx.session) == :ok
    assert Tmux.presence(ctx.session) == :gone
    refute alive?(pid)
  end

  test "an agent that has gone already is stopped", ctx do
    assert Tmux.kill(ctx.session) == :ok
    assert Tmux.stop(ctx.session) == :ok
  end
end
