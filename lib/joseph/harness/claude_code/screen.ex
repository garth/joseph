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

  alias Joseph.Harness.Tmux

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

  @doc """
  What the prompt box holds, from a capture with its colours
  (`tmux capture-pane -e`): `:empty`, `{:text, text}` with its rows as
  they show, or `:dialog` when there is no prompt box. The suggestion
  Claude Code draws faint in an empty prompt is not text.
  """
  def box(screen) when is_binary(screen) do
    lines = screen |> Tmux.unfaint() |> String.split("\n") |> Enum.map(&String.trim_trailing/1)

    case prompt_box(lines) do
      [@marker <> first | rest] ->
        text = Enum.join([first | rest], "\n")
        if blank?(text), do: :empty, else: {:text, text}

      _ ->
        :dialog
    end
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
