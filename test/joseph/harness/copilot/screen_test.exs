defmodule Joseph.Harness.Copilot.ScreenTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot.Screen

  defp screen(name), do: File.read!("test/support/fixtures/copilot/#{name}.screen")

  test "the empty prompt is where a message can go" do
    assert Screen.state(screen("idle")) == :prompt
    assert Screen.waiting(screen("idle")) == nil
  end

  test "a prompt with text in it is a draft" do
    assert Screen.state(screen("draft")) == :draft
    assert Screen.waiting(screen("draft")) == nil
  end

  test "the question about trusting a folder is a dialog the agent waits at" do
    assert Screen.state(screen("trust")) == :dialog

    assert Screen.waiting(screen("trust")) == %{
             kind: "trust_prompt",
             message: "Confirm folder trust: Do you trust the files in this folder?"
           }
  end

  test "a permission prompt is a dialog the agent waits at" do
    assert Screen.state(screen("path")) == :dialog

    assert Screen.waiting(screen("path")) == %{
             kind: "approval_prompt",
             message: "Allow path access: Do you want to allow this?"
           }
  end

  test "a screen with neither a prompt nor marked answers waits at nothing" do
    assert Screen.state("Loading…\n") == :dialog
    assert Screen.waiting("Loading…\n") == nil
  end

  # First review of PR #241, M3: the question was cut to its last lines
  # before it was masked, which took a key's first line away.
  test "a private key above the answers is masked before the question is cut" do
    body =
      for i <- 1..25, do: "b3BlbnNzaC1rZXktdjEAAAAABG5vbmU" <> String.duplicate(<<?a + i>>, 32)

    text = """
    Allow file write
    -----BEGIN RSA PRIVATE KEY-----
    #{Enum.join(body, "\n")}
    -----END RSA PRIVATE KEY-----

    ❯ 1. Yes
      2. No (Esc)
    """

    assert %{kind: "approval_prompt", message: message} = Screen.waiting(text)
    refute message =~ "b3BlbnNzaC1rZXk"
    assert message =~ "[private key redacted]"
  end

  # Second review of PR #241, R6.
  test "a token broken over two rows inside the box is masked" do
    {first, rest} = String.split_at("ghp_" <> "R7kQ2mZx9LbT4vNw8YcD1sHf6JpG3aEu5XtK", 22)

    text = """
    ╭──────────────────────────────────────────────╮
    │ Do you want to open https://e.org/#{first} │
    │ #{rest} now?                      │
    │                                              │
    │ ❯ 1. Yes                                     │
    │   2. No (Esc)                                │
    ╰──────────────────────────────────────────────╯
    """

    assert %{kind: "dialog", message: message} = Screen.waiting(text)
    assert message =~ "Do you want to open"
    refute message =~ first
    refute message =~ rest
  end

  test "another dialog is named for what it says" do
    rule = String.duplicate("─", 40)

    text = """
    ╭#{rule}╮
    │ Session in use                         │
    │ #{rule} │
    │ This session appears to be in use.     │
    │                                        │
    │ ❯ 1. Resume anyway                     │
    │   2. Go back (Esc)                     │
    ╰#{rule}╯
    """

    assert %{kind: "session_in_use", message: "Session in use" <> _} = Screen.waiting(text)
  end
end
