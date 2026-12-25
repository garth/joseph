defmodule Joseph.Harness.ClaudeCode.ScreenTest do
  # The screens are taken from Claude Code 2.1.331 in tmux, cut down in
  # width and height.
  use ExUnit.Case, async: true

  alias Joseph.Harness.ClaudeCode.Screen

  @rule String.duplicate("─", 60)
  @nbsp " "

  # The line as Claude Code 2.1.357 draws it, with its colours.
  defp box(line) do
    """
    \e[38;5;244m#{@rule}
    #{line}
    \e[38;5;244m#{@rule}
    \e[39m  \e[38;5;220m⏵⏵ auto mode on\e[38;5;248m (shift+tab to cycle)\e[39m
    """
  end

  test "a suggested prompt is no draft, and what a person typed is one" do
    state = &(&1 |> box() |> Screen.without_suggestion() |> Screen.state())
    assert state.("\e[39m❯#{@nbsp}\e[7mA\e[0;2mll done.\e[0m") == :prompt
    assert state.("\e[39m❯#{@nbsp}\e[7m \e[0m") == :prompt

    # The cursor on the first letter, one word that is faint, and a
    # suggestion that is not drawn faint, which cannot be told from a draft.
    assert state.("\e[39m❯#{@nbsp}\e[7mA\e[0mll done.") == :draft
    assert state.("\e[39m❯#{@nbsp}\e[7mA\e[0;2mll\e[0m done.") == :draft
    assert state.("\e[39m❯#{@nbsp}\e[7mA\e[0;38;5;240mll done.\e[0m") == :draft
    assert state.("\e[39m❯#{@nbsp}All done.\e[7m \e[0m") == :draft
  end

  test "the empty prompt of a working agent takes a message" do
    screen = """
    ● Look at the screen

    ✻ Nucleating… (2m 34s · ↓ 14.2k tokens)
      ⎿  Tip: Use /btw to ask a side question without interrupting Claude

    #{@rule}
    ❯#{@nbsp}
    #{@rule}
      ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt
    """

    assert Screen.state(screen) == :prompt
  end

  test "so does the empty prompt of a waiting agent, with blank lines below it" do
    screen = """
    ● finished

    ✻ Cooked for 0s

    #{@rule}
    ❯#{@nbsp}
    #{@rule}
      ⏸ manual mode on · ? for shortcuts



    """

    assert Screen.state(screen) == :prompt
  end

  test "a permission prompt does not" do
    screen = """
    ❯ Create a file /tmp/outside.txt containing hello, using the Write tool.

    ● Write(/tmp/outside.txt)

    #{@rule}
     Create file
     ../../../outside.txt
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
      1 hello
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     Do you want to create outside.txt?
     ❯ 1. Yes
       2. Yes, and switch to accept edits for this session
       3. No

     Esc to cancel · Tab to amend
    """

    assert Screen.state(screen) == :dialog
  end

  test "nor does a permission prompt below a conversation that has ruled lines in it" do
    screen = """
    #{@rule}
    ❯#{@nbsp}
    #{@rule}
    ● Write(/tmp/outside.txt)

    #{@rule}
     Create file
     Do you want to create outside.txt?
     ❯ 1. Yes
       2. No

     Esc to cancel · Tab to amend
    """

    assert Screen.state(screen) == :dialog
  end

  test "nor does the question about trusting a folder" do
    screen = """
    #{@rule}
     Accessing workspace:

     /var/lib/joseph/scratch/work

     Quick safety check: Is this a project you created or one you trust?

     ❯ No, exit
       Yes, I trust this folder

     Enter to confirm · Esc to cancel
    """

    assert Screen.state(screen) == :dialog
  end

  test "a prompt with something in it is left alone" do
    typed = """
    #{@rule}
    ❯#{@nbsp}half a thought
    #{@rule}
      ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt
    """

    pasted = """
    #{@rule}
    ❯#{@nbsp}[Pasted text #1 +3 lines]
    #{@rule}
      paste again to expand
    """

    waiting = """
    ❯ Extra instruction, line one.
      Line two.
      ⎿  Queued · ctrl+x ctrl+s to send now

    #{@rule}
    ❯#{@nbsp}Press up to edit queued messages
    #{@rule}
      ⏸ manual mode on · esc to interrupt
    """

    several_lines = """
    #{@rule}
    ❯#{@nbsp}first line
      second line
    #{@rule}
      ⏸ manual mode on · esc to interrupt
    """

    for screen <- [typed, pasted, waiting, several_lines] do
      assert Screen.state(screen) == :draft
    end
  end

  test "a screen with no prompt on it is not one to type into" do
    assert Screen.state("") == :dialog
    assert Screen.state("$ claude\nstarting…\n") == :dialog
    assert Screen.state("#{@rule}\n❯#{@nbsp}\n") == :dialog
  end
end
