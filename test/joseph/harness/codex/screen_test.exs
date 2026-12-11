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

  test "the text of a one-line draft is read without the marker or a hint" do
    draft = """
    #{@rule}
    #{@marker} /compact
    #{@rule}
    #{@status}
    """

    empty = """
    #{@rule}
    #{@marker} \e[2mAsk Codex to do anything\e[0m
    #{@rule}
    #{@status}
    """

    assert Screen.draft(draft) == "/compact"
    assert Screen.draft(empty) == nil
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

  describe "waiting/1" do
    # Whole screens from Codex 0.177 in tmux, 100 columns by 30 lines, with
    # the paths changed.
    defp fixture(name), do: File.read!("test/support/fixtures/codex/#{name}.screen")

    test "finds the question about trusting a folder" do
      screen = fixture("trust")
      assert Screen.state(screen) == :dialog

      assert Screen.waiting(screen) == %{
               kind: "trust_prompt",
               message:
                 "Trust this folder? Codex can read, edit, and run files here, subject to " <>
                   "your permission settings. Folder settings can run code automatically, " <>
                   "even without a model request. Continue only if you trust these files. " <>
                   "Your trust decision will be saved."
             }
    end

    test "finds the sign-in screen" do
      assert Screen.waiting(fixture("login")) == %{
               kind: "login_prompt",
               message: "Choose how you want to use Codex."
             }
    end

    test "finds an approval prompt, with its question" do
      screen = """
        • Ran ls
          └ mix.exs

        Would you like to run the following command?

        Reason: Create the file outside the workspace

        $ touch /home/user/.cache/x

      #{@marker} 1. Yes, proceed (y)
        2. Yes, and don't ask again for commands that start with `touch` (p)
        3. No, and tell Codex what to do differently (esc)

        Press enter to confirm or esc to cancel
      """

      assert Screen.waiting(screen) == %{
               kind: "approval_prompt",
               message: "Would you like to run the following command?"
             }
    end

    test "names a dialog it does not know by what it says" do
      screen = """
        Choose a status line provider

      #{@marker} 1. Built in
        2. Custom command
      """

      assert Screen.waiting(screen) == %{kind: "dialog", message: "Choose a status line provider"}
    end

    test "finds nothing at the prompt, at work or on a screen that is still being drawn" do
      assert Screen.waiting(fixture("idle")) == nil

      assert Screen.waiting("""
             • Working (2s • esc to interrupt)
             #{@rule}
             #{@marker} \e[2mAsk Codex to do anything\e[0m
             #{@rule}
             #{@status}
             """) == nil

      # A numbered list the agent wrote above a draft is no dialog.
      assert Screen.waiting("""
             › 1. First step
               2. Second step
             #{@rule}
             #{@marker} draft text
             #{@rule}
             #{@status}
             """) == nil

      assert Screen.waiting("") == nil
      assert Screen.waiting("Loading…\n") == nil
    end
  end

  test "plain/1 takes out the control sequences" do
    assert Screen.plain("#{@marker} \e[2mAsk\e[0m") == "› Ask"
  end
end
