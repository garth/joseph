defmodule Joseph.Harness.OpenCode.ScreenTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.OpenCode.Screen

  defp screen(name), do: File.read!("test/support/fixtures/open_code/#{name}.screen")

  test "the empty composer is where a message can go, with the sidebar beside it" do
    assert Screen.state(screen("empty")) == :prompt
    assert Screen.waiting(screen("empty")) == nil
  end

  test "the composer stays open while a turn runs" do
    assert Screen.state(screen("busy")) == :prompt
  end

  test "a composer with text in it is a draft, idle or busy" do
    assert Screen.state(screen("draft")) == :draft
    assert Screen.state(screen("busy_draft")) == :draft
  end

  test "a permission question is a dialog the agent waits at" do
    assert Screen.state(screen("permission")) == :dialog

    assert Screen.waiting(screen("permission")) == %{
             kind: "approval_prompt",
             message: "Permission required: $ echo plain"
           }
  end

  test "a screen with no composer is a dialog that waits at nothing known" do
    assert Screen.state("Loading…\n") == :dialog
    assert Screen.waiting("Loading…\n") == nil
  end

  test "a user's message drawn with the same bar is not taken for the composer" do
    message = "  ┃\n  ┃  hello\n  ┃\n\n     Reply.\n"
    assert Screen.state(message) == :dialog
  end
end
