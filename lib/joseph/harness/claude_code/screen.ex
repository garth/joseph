defmodule Joseph.Harness.ClaudeCode.Screen do
  @moduledoc """
  Reads Claude Code's screen, as tmux captures it, to tell whether text
  typed now would go into its prompt.

  While Claude Code works it keeps its prompt at the bottom of the screen,
  between two ruled lines, and a message entered there waits for the
  agent's next step. A permission prompt, the question about trusting a
  folder and every other dialog take the prompt's place, and there Enter
  chooses whichever answer is marked. So a message is only typed in when
  the prompt is on the screen and empty.

  The check looks for what is known to be safe and treats everything else
  as unsafe. If a later Claude Code draws its prompt differently, messages
  wait for the end of the turn as they would in any other harness.
  """

  @rule ~r/^─{10,}$/u
  @marker "❯"

  @doc """
  What the bottom of the screen shows:

    * `:prompt` is the empty prompt, which takes a message
    * `:draft` is the prompt with something in it: text someone attached
      to the terminal is typing, or Claude Code's note about a message it
      has not taken up yet
    * `:dialog` is anything else
  """
  def state(screen) when is_binary(screen) do
    lines =
      screen
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)

    case prompt_box(lines) do
      [line] ->
        case String.split_at(line, 1) do
          {@marker, rest} -> if blank?(rest), do: :prompt, else: :draft
          _ -> :dialog
        end

      [first | _] ->
        if String.starts_with?(first, @marker), do: :draft, else: :dialog

      _ ->
        :dialog
    end
  end

  # A suggested prompt as Claude Code draws it in an empty box: the first
  # letter in reverse video, where the cursor is, and all the rest faint.
  # What a person has typed is never faint.
  @suggestion ~r/^((?:\e\[39m)?#{@marker})\x{00A0}\e\[7m[^\e]\e\[0;2m[^\e]+(?:\e\[0m)?$/mu
  @sequence ~r/\e\[[0-9;:?]*[A-Za-z]/

  @doc """
  A capture with its colours as plain text, without the prompt that Claude
  Code suggests in an empty box, so that `state/1` reads that box as empty.
  """
  def without_suggestion(screen) do
    screen |> String.replace(@suggestion, "\\1") |> String.replace(@sequence, "")
  end

  # The lines between the last two ruled lines on the screen. Below the
  # prompt there is only the status line and its hints, so a pair of rules
  # further up is something else: a table in the conversation, say, above
  # a dialog.
  defp prompt_box(lines) do
    rules = for {line, index} <- Enum.with_index(lines), line =~ @rule, do: index

    with [bottom, top | _] <- Enum.reverse(rules),
         below = Enum.drop(lines, bottom + 1),
         true <- Enum.count(below, &(&1 != "")) <= 4 do
      Enum.slice(lines, (top + 1)..(bottom - 1)//1)
    else
      _ -> nil
    end
  end

  # Claude Code puts a no-break space after the marker.
  defp blank?(text), do: String.replace(text, ~r/[\s\x{00A0}]/u, "") == ""
end
