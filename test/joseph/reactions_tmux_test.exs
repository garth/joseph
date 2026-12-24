defmodule Joseph.ReactionsTmuxTest do
  # A reaction from the user reaches Joseph's agent as text typed into its
  # terminal, through a real tmux session.
  use Joseph.DataCase

  @moduletag :tmux

  import Joseph.SessionHelpers

  alias Joseph.Harness.Tmux
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    session = create_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, _} = Sessions.set_status(session.id, "starting")
    :ok = Sessions.signal(session.id, "ready")

    dir = Path.join(System.tmp_dir!(), "joseph-reaction-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    :ok = Tmux.start(session, ["env", "PS1=$ ", "sh"], dir)
    wait_for_prompt(session)

    on_exit(fn ->
      Tmux.kill(session)
      File.rm_rf!(dir)
    end)

    %{session: session, dir: dir}
  end

  defp read_when_written(path, tries \\ 100) do
    case File.read(path) do
      {:ok, text} when text != "" -> text
      _ when tries > 0 -> Process.sleep(20) && read_when_written(path, tries - 1)
      _ -> flunk("nothing was written to #{path}")
    end
  end

  test "the emoji in a reaction arrive as they were chosen", %{session: session, dir: dir} do
    {:ok, question} =
      Tasks.notify_user(session, "Shall the 👨‍👩‍👧 go? 🏳️‍🌈", nil, [
        %{"emoji" => "👍🏽", "label" => "Yes ✅"},
        "👎"
      ])

    {:ok, input} = Reactions.choose(session, question.seq, "👍🏽")

    # The agent is a program that writes down what is typed into it.
    out = Path.join(dir, "typed.txt")
    at_prompt = fn _screen -> :prompt end
    :ok = Tmux.submit(session, "cat > typed.txt", dir, at_prompt)
    :ok = Tmux.submit(session, input.body, dir, at_prompt)
    :ok = Tmux.send_key(session, "C-d")

    assert read_when_written(out) == input.body <> "\n"
    assert input.body =~ ~s("emoji": "👍🏽")
    assert input.body =~ "Shall the 👨‍👩‍👧 go? 🏳️‍🌈"
  end
end
