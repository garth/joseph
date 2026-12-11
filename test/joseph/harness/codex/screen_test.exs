defmodule Joseph.Harness.Codex.ScreenTest do
  # The screens are taken from Codex 0.177 in tmux with `capture-pane -e`,
  # cut down in width and height.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Codex.Screen

  @rule "\e[38;2;128;128;128m" <> String.duplicate("─", 60)
  @marker "\e[1m\e[39m›\e[0m"
  @status "\e[39m  \e[38;2;246;226;183mGPT-5.6-Luna low\e[39m · \e[38;2;171;223;167m/work\e[39m\n" <>
            "  \e[1m←\e[0m for agents · \e[1m?\e[0m for shortcuts"

  test "the empty prompt, with its faint hint, takes a message" do
    screen = """
    › Run the shell command: echo hi.
        ▸ Ran echo hi
    • Working (2s • esc to interrupt)
    #{@rule}
    #{@marker} \e[2mAsk Codex to do anything\e[0m
    #{@rule}
    #{@status}
    """

    assert Screen.state(screen) == :prompt
  end

  test "text someone typed is a draft" do
    screen = """
    #{@rule}
    #{@marker} draft text
    #{@rule}
    #{@status}
    """

    assert Screen.state(screen) == :draft
  end

  test "a draft of several lines is a draft too" do
    screen = """
    #{@rule}
    #{@marker} first line
      second line
    #{@rule}
    #{@status}
    """

    assert Screen.state(screen) == :draft
  end

  test "an approval prompt is a dialog, though its chosen answer is marked the same way" do
    screen = """
      Would you like to run the following command?

      $ touch /home/user/.cache/x

    #{@marker} 1. Yes, proceed (y)
      2. No, and tell Codex what to do differently (esc)

      Press enter to confirm or esc to cancel
    """

    assert Screen.state(screen) == :dialog
  end

  test "a screen with no prompt box is a dialog" do
    assert Screen.state("") == :dialog
    assert Screen.state("Loading…\n") == :dialog
  end

  test "plain/1 takes out the control sequences" do
    assert Screen.plain("#{@marker} \e[2mAsk\e[0m") == "› Ask"
  end
end
