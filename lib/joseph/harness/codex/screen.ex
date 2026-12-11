defmodule Joseph.Harness.Codex.Screen do
  @moduledoc """
  Reads the Codex screen, as tmux captures it with its colours, to tell
  whether text typed now would go into its prompt.

  Codex keeps its prompt near the bottom of the screen, between two
  ruled lines, with a status line and its hints below. The prompt begins
  with `›`. An empty prompt shows a hint, such as "Ask Codex to do
  anything", drawn faint, so the screen has to be read with its colours
  to tell a hint from text someone typed. A message typed while Codex
  works is given to the agent at its next step. An approval prompt and
  every other dialog take the prompt's place, and there Enter chooses
  whichever answer is marked, which is also drawn with `›`. So a message
  is only typed in when the prompt is on the screen and empty.

  As with Claude Code, the check looks for what is known to be safe and
  treats everything else as unsafe.
  """

  @rule ~r/^─{10,}$/u
  @marker "›"

  # A control sequence: colours, bold, faint and the rest.
  @sequence ~r/\e\[[0-9;:?]*[A-Za-z]/
  # Faint text, up to the sequence that ends it or the end of the line.
  @faint ~r/\e\[2m.*?(?=\e\[(?:0|22)?m|$)/u

  @doc """
  What the bottom of the screen shows, from a capture with its colours
  (`tmux capture-pane -e`): `:prompt`, `:draft` or `:dialog`, as for
  `Joseph.Harness.ClaudeCode.Screen.state/1`.
  """
  def state(screen) when is_binary(screen) do
    lines =
      screen
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)

    case prompt_box(lines) do
      [line] ->
        plain = plain(line)

        cond do
          not String.starts_with?(plain, @marker) -> :dialog
          blank?(line |> String.replace(@faint, "") |> plain() |> drop_marker()) -> :prompt
          true -> :draft
        end

      [first | _] ->
        if String.starts_with?(plain(first), @marker), do: :draft, else: :dialog

      _ ->
        :dialog
    end
  end

  @doc "A line or a screen without its control sequences."
  def plain(text), do: String.replace(text, @sequence, "")

  defp drop_marker(text) do
    case String.split_at(text, 1) do
      {@marker, rest} -> rest
      _ -> text
    end
  end

  # The lines between the last two ruled lines on the screen. Below the
  # prompt there are only the status line and its hints.
  defp prompt_box(lines) do
    rules = for {line, index} <- Enum.with_index(lines), plain(line) =~ @rule, do: index

    with [bottom, top | _] <- Enum.reverse(rules),
         below = Enum.drop(lines, bottom + 1),
         true <- Enum.count(below, &(String.trim(plain(&1)) != "")) <= 4 do
      Enum.slice(lines, (top + 1)..(bottom - 1)//1)
    else
      _ -> nil
    end
  end

  defp blank?(text), do: String.replace(text, ~r/[\s\x{00A0}]/u, "") == ""
end
