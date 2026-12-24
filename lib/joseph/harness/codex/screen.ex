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

  alias Joseph.Harness.Tmux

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

  # The answer a dialog has marked: `› 1. Trust and continue`, or
  # `> 1. Sign in with ChatGPT` on the sign-in screen.
  @chosen ~r/^\s*[›>]\s*\d+\.\s+\S/u
  @first_option ~r/^\s*(?:[›>]\s*)?1\.\s+\S/u

  @doc """
  What the prompt box holds, from a capture with its colours: `:empty`,
  `{:text, text}` with its rows as they show, or `:dialog` when there is
  no prompt box. The hint in an empty prompt is not text.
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

  # How far above its answers a dialog's question is looked for.
  @question_lines 12

  @doc """
  What the screen shows Codex waiting at for a person, or `nil`: a map
  with `:kind` and `:message`, the dialog's question as it reads on the
  screen.

  A dialog is a screen with no prompt box (see `state/1`) and a list of
  numbered answers, one of them marked. The kinds are `trust_prompt`
  ("Trust this folder?"), `login_prompt` (Codex is not signed in),
  `approval_prompt` (a command, an edit, a permission or a tool call to
  approve) and `dialog` for any other.
  """
  def waiting(screen) when is_binary(screen) do
    lines =
      screen
      |> String.split("\n")
      |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))

    with :dialog <- state(screen),
         chosen when is_integer(chosen) <- Enum.find_index(lines, &(&1 =~ @chosen)) do
      above = Enum.take(lines, first_option(lines, chosen))
      text = Enum.join(lines, "\n")
      %{kind: kind(text), message: question(above)}
    else
      _ -> nil
    end
  end

  defp first_option(lines, chosen) do
    lines
    |> Enum.take(chosen + 1)
    |> Enum.with_index()
    |> Enum.filter(fn {line, _index} -> line =~ @first_option end)
    |> List.last()
    |> case do
      {_line, index} -> index
      nil -> chosen
    end
  end

  defp kind(text) do
    cond do
      text =~ ~r/Trust this folder\?|Do you trust the (files|contents)/ -> "trust_prompt"
      text =~ ~r/Sign in with|Sign in to/ -> "login_prompt"
      text =~ ~r/Would you like to|Approve |Allow / -> "approval_prompt"
      true -> "dialog"
    end
  end

  # The paragraph nearest above the answers that asks something, or failing
  # that the nearest paragraph, as one line. What is above the answers is
  # masked whole before it is cut, so that a private key whose first line
  # is above the cut is still found.
  defp question(above) do
    paragraphs =
      above
      |> masked_lines()
      |> Enum.take(-@question_lines)
      |> Enum.chunk_by(&(String.trim(&1) == ""))
      |> Enum.reject(fn [line | _] -> String.trim(line) == "" end)
      |> Enum.map(fn lines -> Enum.map_join(lines, " ", &String.trim/1) end)

    asking = paragraphs |> Enum.reverse() |> Enum.find(&String.contains?(&1, "?"))

    case asking || List.last(paragraphs) do
      nil -> nil
      text -> String.replace(text, ~r/\s+/u, " ")
    end
  end

  defp masked_lines(lines),
    do: lines |> Enum.join("\n") |> Joseph.Secrets.masked(rows: true) |> String.split("\n")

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
