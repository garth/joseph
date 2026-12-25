defmodule Joseph.Harness.Codex.ScreenTest do
  # The screens are taken from Codex 0.177 in tmux with `capture-pane -e`,
  # cut down in width and height.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Codex.Screen

  @rule "\e[38;2;128;128;128m" <> String.duplicate("─", 60)
  @marker "\e[1m\e[39m›\e[0m"
  @status "\e[39m  \e[38;2;246;226;183mGPT-5.6-Luna low\e[39m · \e[38;2;171;223;167m/work\e[39m\n" <>
            "  \e[1m←\e[0m for agents · \e[1m?\e[0m for shortcuts"

  # The masking gets half a minute in place of the server's second, which a
  # busy machine can use up before it has compiled the rules.
  defp waiting(screen), do: Screen.waiting(screen, timeout: 30_000)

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

  describe "waiting/1" do
    # Whole screens from Codex 0.177 in tmux, 100 columns by 30 lines, with
    # the paths changed.
    defp fixture(name), do: File.read!("test/support/fixtures/codex/#{name}.screen")

    test "finds the question about trusting a folder" do
      screen = fixture("trust")
      assert Screen.state(screen) == :dialog

      assert waiting(screen) == %{
               kind: "trust_prompt",
               message:
                 "Trust this folder? Codex can read, edit, and run files here, subject to " <>
                   "your permission settings. Folder settings can run code automatically, " <>
                   "even without a model request. Continue only if you trust these files. " <>
                   "Your trust decision will be saved."
             }
    end

    test "finds the sign-in screen" do
      assert waiting(fixture("login")) == %{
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

      assert waiting(screen) == %{
               kind: "approval_prompt",
               message: "Would you like to run the following command?"
             }
    end

    # First review of PR #241, M3: the question was cut to its last lines
    # before it was masked, which took a key's first line away.
    test "masks a private key above the answers before it keeps the last lines" do
      body =
        for i <- 1..25,
            do: "  b3BlbnNzaC1rZXktdjEAAAAABG5vbmU" <> String.duplicate(<<?a + i>>, 32)

      screen = """
        Approve writing this file

        -----BEGIN RSA PRIVATE KEY-----
      #{Enum.join(body, "\n")}
        -----END RSA PRIVATE KEY-----

      #{@marker} 1. Yes, proceed (y)
        2. No, and tell Codex what to do differently (esc)
      """

      assert %{kind: "approval_prompt", message: message} = waiting(screen)
      refute message =~ "b3BlbnNzaC1rZXk"
      assert message =~ "[private key redacted]"
    end

    # Second review of PR #241, R6: Codex breaks a word wider than the
    # dialog itself, and the two rows were joined with a space.
    test "masks a token broken over two rows of the question" do
      {first, rest} = String.split_at("ghp_" <> "R7kQ2mZx9LbT4vNw8YcD1sHf6JpG3aEu5XtK", 22)

      screen = """
        Would you like to run curl https://example.org/hook?key=#{first}
        #{rest} now?

      #{@marker} 1. Yes, proceed (y)
        2. No, and tell Codex what to do differently (esc)
      """

      assert %{kind: "approval_prompt", message: message} = waiting(screen)
      assert message =~ "Would you like to run curl"
      assert message =~ "now?"
      refute message =~ first
      refute message =~ rest
    end

    test "withholds a question that could not be checked for secrets" do
      words = String.duplicate("password: zebra9quartz ", 50_000)
      screen = "  Allow this? #{words}\n\n#{@marker} 1. Yes, proceed (y)\n  2. No (esc)\n"

      assert %{kind: "approval_prompt", message: "[withheld: " <> _ = message} = waiting(screen)
      refute message =~ "zebra9quartz"
    end

    test "names a dialog it does not know by what it says" do
      screen = """
        Choose a status line provider

      #{@marker} 1. Built in
        2. Custom command
      """

      assert waiting(screen) == %{kind: "dialog", message: "Choose a status line provider"}
    end

    test "finds nothing at the prompt, at work or on a screen that is still being drawn" do
      assert waiting(fixture("idle")) == nil

      assert waiting("""
             • Working (2s • esc to interrupt)
             #{@rule}
             #{@marker} \e[2mAsk Codex to do anything\e[0m
             #{@rule}
             #{@status}
             """) == nil

      # A numbered list the agent wrote above a draft is no dialog.
      assert waiting("""
             › 1. First step
               2. Second step
             #{@rule}
             #{@marker} draft text
             #{@rule}
             #{@status}
             """) == nil

      assert waiting("") == nil
      assert waiting("Loading…\n") == nil
    end
  end

  test "plain/1 takes out the control sequences" do
    assert Screen.plain("#{@marker} \e[2mAsk\e[0m") == "› Ask"
  end
end
