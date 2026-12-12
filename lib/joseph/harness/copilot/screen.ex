defmodule Joseph.Harness.Copilot.Screen do
  @moduledoc """
  Reads the GitHub Copilot CLI screen, as tmux captures it, to tell whether
  text typed now would go into its prompt, and what dialog it shows.

  Copilot keeps its prompt near the bottom of the screen, between two
  ruled lines, with one line of status and hints below. The prompt begins
  with `❯` and shows no hint when it is empty. It stays on the screen
  while a turn runs (the status line then says "Working"), and a message
  typed then is queued for the agent. A dialog, such as the question
  about trusting a folder, a permission prompt or "Session in use", is
  drawn in a box in the prompt's place, with numbered answers of which
  the marked one starts with `❯`, so Enter there answers the dialog. A
  message is therefore only typed in when the prompt is on the screen and
  empty.

  As with the other harnesses, the check looks for what is known to be
  safe and treats everything else as unsafe. The screen is not a stable
  interface; this is what Copilot CLI 1.0.108 draws.
  """

  @rule ~r/^─{10,}$/u
  @marker "❯"

  # A control sequence: colours, bold, faint and the rest.
  @sequence ~r/\e\[[0-9;:?]*[A-Za-z]/

  @doc """
  What the bottom of the screen shows: `:prompt` when Copilot's own prompt
  is there and empty, `:draft` when it holds text nobody has sent, and
  `:dialog` when anything else has taken its place.
  """
  def state(screen) when is_binary(screen) do
    lines =
      screen
      |> String.split("\n")
      |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))

    case prompt_box(lines) do
      [line | rest] ->
        cond do
          not String.starts_with?(line, @marker) -> :dialog
          rest == [] and blank?(drop_marker(line)) -> :prompt
          true -> :draft
        end

      _ ->
        :dialog
    end
  end

  # The answer a dialog has marked, inside the dialog's box: `│ ❯ 1. Yes`.
  @chosen ~r/^[│\s]*❯\s*\d+\.\s+\S/u
  @first_option ~r/^\s*(?:❯\s*)?1\.\s+\S/u

  # How far above its answers a dialog's question is looked for.
  @question_lines 20

  @doc """
  What the screen shows Copilot waiting at for a person, or `nil`: a map
  with `:kind` and `:message`, the dialog's question as it reads on the
  screen.

  A dialog is a screen with no prompt (see `state/1`) and a list of
  numbered answers, one of them marked. The kinds are `trust_prompt`
  ("Confirm folder trust"), `login_prompt`, `approval_prompt` (a
  permission to allow a tool, a path or an address), `session_in_use`
  (another process holds the session) and `dialog` for any other.
  """
  def waiting(screen) when is_binary(screen) do
    lines =
      screen
      |> String.split("\n")
      |> Enum.map(&(&1 |> plain() |> unbox()))

    with :dialog <- state(screen),
         chosen when is_integer(chosen) <-
           Enum.find_index(screen |> String.split("\n") |> Enum.map(&plain/1), &(&1 =~ @chosen)) do
      above = Enum.take(lines, first_option(lines, chosen))
      text = Enum.join(lines, "\n")
      %{kind: kind(text), message: question(above, text)}
    else
      _ -> nil
    end
  end

  @option ~r/^(❯\s*)?(\d+)\.\s+(.*\S)\s*$/u

  @doc """
  The approval dialog at the bottom of the screen, read from the dialog's
  own box and nothing else on the screen, or `nil` when there is none:

    * `:title`, its first line, such as "Allow path access"
    * `:subject`, the text of the one box inside the dialog, which holds
      what it asks about (a path, with `->` and where it leads for a
      link), its lines joined as they wrap. `nil` when the dialog has no
      box inside it, or more than one
    * `:options`, its numbered answers as `{number, label}`
    * `:chosen`, the answer that is marked, as `{number, label}`
  """
  def approval(screen) when is_binary(screen) do
    lines = screen |> String.split("\n") |> Enum.map(&(&1 |> plain() |> String.trim()))

    with :dialog <- state(screen),
         chosen when is_integer(chosen) <- Enum.find_index(lines, &(&1 =~ @chosen)),
         top when is_integer(top) <- border_above(lines, chosen),
         bottom when is_integer(bottom) <- border_below(lines, chosen) do
      body = lines |> Enum.slice((top + 1)..(bottom - 1)//1) |> Enum.map(&strip_border/1)

      options =
        for line <- body, [_, mark, n, label] <- [Regex.run(@option, line)], do: {mark, n, label}

      %{
        title: body |> Enum.reject(&(&1 == "")) |> List.first(),
        subject: inner_box(body),
        options: for({_mark, n, label} <- options, do: {String.to_integer(n), label}),
        chosen:
          Enum.find_value(options, fn {mark, n, label} ->
            if mark != "", do: {String.to_integer(n), label}
          end)
      }
    else
      _ -> nil
    end
  end

  # The dialog's own borders: the nearest line above (or below) the marked
  # answer that begins a box, and not one drawn inside the dialog.
  defp border_above(lines, index) do
    lines
    |> Enum.take(index)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {line, i} -> if String.starts_with?(line, "╭"), do: i end)
  end

  defp border_below(lines, index) do
    lines
    |> Enum.with_index()
    |> Enum.drop(index + 1)
    |> Enum.find_value(fn {line, i} -> if String.starts_with?(line, "╰"), do: i end)
  end

  # A line of the dialog without the dialog's own border on either side.
  defp strip_border(line) do
    line
    |> String.replace(~r/^│/u, "")
    |> String.replace(~r/│$/u, "")
    |> String.trim()
  end

  # The text of the one box inside the dialog, its lines joined.
  defp inner_box(body) do
    boxes =
      body
      |> Enum.chunk_while(
        nil,
        fn line, box ->
          cond do
            is_nil(box) and String.starts_with?(line, "╭") -> {:cont, []}
            is_nil(box) -> {:cont, nil}
            String.starts_with?(line, "╰") -> {:cont, Enum.reverse(box), nil}
            true -> {:cont, [strip_border(line) | box]}
          end
        end,
        fn _box -> {:cont, nil} end
      )

    case boxes do
      [box] -> Enum.join(box)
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
      text =~ ~r/Confirm folder trust|Do you trust the files/ -> "trust_prompt"
      text =~ ~r/Session in use/ -> "session_in_use"
      text =~ ~r/Sign in|Log in to|not signed in/i -> "login_prompt"
      text =~ ~r/Do you want to allow|Allow |Do you want to run|Approve / -> "approval_prompt"
      true -> "dialog"
    end
  end

  # The dialog's title and the paragraph nearest above the answers that
  # asks something, as one line.
  defp question(above, _text) do
    paragraphs =
      above
      |> Enum.take(-@question_lines)
      |> Enum.map(&if(&1 =~ ~r/^[─╭╰]/u, do: "", else: &1))
      |> Enum.chunk_by(&(String.trim(&1) == ""))
      |> Enum.reject(fn [line | _] -> String.trim(line) == "" end)
      |> Enum.map(fn lines -> Enum.map_join(lines, " ", &String.trim/1) end)

    title = List.first(paragraphs)
    asking = paragraphs |> Enum.reverse() |> Enum.find(&String.contains?(&1, "?"))

    [title, asking]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> case do
      [] -> nil
      parts -> parts |> Enum.join(": ") |> String.replace(~r/\s+/u, " ")
    end
  end

  @doc "A line or a screen without its control sequences."
  def plain(text), do: String.replace(text, @sequence, "")

  # A line of a dialog without the box drawn round it: the borders, `│`,
  # of the dialog and of any box inside it.
  defp unbox(line) do
    line
    |> String.trim()
    |> String.replace(~r/^(?:│\s*)+/u, "")
    |> String.replace(~r/(?:\s*│)+$/u, "")
    |> String.trim_trailing()
  end

  defp drop_marker(text) do
    case String.split_at(text, 1) do
      {@marker, rest} -> rest
      _ -> text
    end
  end

  # The lines between the last two ruled lines on the screen. Below the
  # prompt there is only the status line.
  defp prompt_box(lines) do
    rules = for {line, index} <- Enum.with_index(lines), line =~ @rule, do: index

    with [bottom, top | _] <- Enum.reverse(rules),
         below = Enum.drop(lines, bottom + 1),
         true <- Enum.count(below, &(String.trim(&1) != "")) <= 3 do
      lines
      |> Enum.slice((top + 1)..(bottom - 1)//1)
      |> Enum.drop_while(&(String.trim(&1) == ""))
    else
      _ -> nil
    end
  end

  defp blank?(text), do: String.replace(text, ~r/[\s\x{00A0}]/u, "") == ""
end
