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
