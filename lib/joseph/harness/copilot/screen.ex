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
  # A numbered answer, marked or not: `❯ 1. Yes`.
  @option ~r/^(❯\s*)?(\d+)\.\s+(.*\S)\s*$/u

  # How far above its answers a dialog's question is looked for.
  @question_lines 20

  @doc """
  What the screen shows Copilot waiting at for a person, or `nil`: a map
  with `:kind` and `:message`, the dialog's question as it reads on the
  screen.

  A dialog is a screen with no prompt (see `state/1`) and a list of
  numbered answers, one of them marked. Where the dialog is a box at the
  bottom of the screen (see `dialog/1`), only what is inside that box
  counts; text above it, such as an earlier dialog still showing, does
  not. The kinds are `trust_prompt` ("Confirm folder trust"),
  `login_prompt`, `approval_prompt` (a permission to allow a tool, a path
  or an address), `session_in_use` (another process holds the session)
  and `dialog` for any other.
  """
  def waiting(screen) when is_binary(screen) do
    case dialog(screen) do
      %{chosen: {_n, _label}, body: body} ->
        lines = Enum.map(body, &unbox/1)
        first = Enum.find_index(body, &(String.trim(&1) =~ @option)) || length(body)
        text = Enum.join(lines, "\n")
        %{kind: kind(text), message: question(Enum.take(lines, first), text)}

      %{} ->
        nil

      nil ->
        loose_waiting(screen)
    end
  end

  # A dialog that is not drawn as a box at the bottom of the screen: the
  # first marked answer anywhere, and the question above it. Only ever
  # reported, never answered.
  defp loose_waiting(screen) do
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

  @doc """
  The dialog Copilot shows at the bottom of the screen, or `nil`.

  It is the box whose bottom border is the last line on the screen that
  is not blank, and whose top border is the nearest line above that has
  the same indent and width, every line between being a line of that box
  (`│` at both ends). Nothing outside the box is read, so an earlier
  dialog, or text drawn like one, higher up the screen counts for
  nothing. A map of:

    * `:title`, its first line, such as "Allow path access"
    * `:body`, its lines without its own border
    * `:options`, the numbered answers outside any box inside it, as
      `{number, label}`
    * `:chosen`, the answer that is marked, as `{number, label}`, or `nil`
      unless exactly one is
    * `:boxes`, the boxes inside it, each the list of its lines without
      their borders and trimmed, or `:unreadable` for one with a line
      that is not bordered on both sides
  """
  def dialog(screen) when is_binary(screen) do
    lines = screen |> String.split("\n") |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))

    with :dialog <- state(screen),
         {bottom, indent, width} <- bottom_border(lines),
         {:ok, top} <- top_border(lines, bottom, indent, width) do
      body =
        lines
        |> Enum.slice((top + 1)..(bottom - 1)//1)
        |> Enum.map(&String.slice(&1, (indent + 1)..-2//1))

      options =
        for line <- body, [_, mark, n, label] <- [Regex.run(@option, String.trim(line))] do
          {mark != "", String.to_integer(n), label}
        end

      %{
        title: body |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != "")),
        body: body,
        options: for({_marked, n, label} <- options, do: {n, label}),
        chosen:
          case for({true, n, label} <- options, do: {n, label}) do
            [one] -> one
            _ -> nil
          end,
        boxes: boxes(body)
      }
    else
      _ -> nil
    end
  end

  @doc """
  The approval dialog at the bottom of the screen (see `dialog/1`), or
  `nil` when there is none:

    * `:title`, its first line, such as "Allow path access"
    * `:subject`, the lines of the one box inside the dialog, which holds
      what it asks about (a path, with `->` and where it leads for a
      link), as they wrap, each trimmed. `nil` when the dialog has no box
      inside it, more than one, or one that cannot be read
    * `:options`, its numbered answers as `{number, label}`
    * `:chosen`, the answer that is marked, as `{number, label}`, or `nil`
      unless exactly one is
  """
  def approval(screen) when is_binary(screen) do
    case dialog(screen) do
      %{options: [_ | _]} = dialog ->
        %{
          title: dialog.title,
          subject:
            case dialog.boxes do
              [lines] when is_list(lines) -> lines
              _ -> nil
            end,
          options: dialog.options,
          chosen: dialog.chosen
        }

      _ ->
        nil
    end
  end

  @doc """
  Whether `lines`, the lines of a box as `approval/1` gives them, show
  exactly `text`. A long text wraps in the box, and where it wraps at a
  space the space is not drawn, so two lines are read as joined directly
  or by one space, whichever gives `text`. That is exact only for a text
  whose words hold no spaces of their own, and whose words end where its
  spaces are: a word cannot be told from the same word with a space at
  its end once the box pads its line.
  """
  def shows?(lines, text) when is_list(lines) and is_binary(text) do
    joins?(Enum.map(lines, &String.trim/1), text)
  end

  defp joins?([], text), do: text == ""

  defp joins?([line | rest], text) do
    if String.starts_with?(text, line) do
      after_line = binary_part(text, byte_size(line), byte_size(text) - byte_size(line))

      joins?(rest, after_line) or
        (rest != [] and String.starts_with?(after_line, " ") and
           joins?(rest, binary_part(after_line, 1, byte_size(after_line) - 1)))
    else
      false
    end
  end

  # The last line that is not blank, if it is the bottom border of a box:
  # its index, the indent and the width of the rule between its corners.
  defp bottom_border(lines) do
    index = lines |> Enum.with_index() |> Enum.reverse() |> Enum.find(fn {l, _} -> l != "" end)

    with {line, i} <- index,
         [_, indent, rule] <- Regex.run(~r/^( *)╰(─+)╯$/u, line) do
      {i, String.length(indent), String.length(rule)}
    else
      _ -> nil
    end
  end

  # The top border that matches the bottom one, with only lines of the
  # box between them.
  defp top_border(lines, bottom, indent, width) do
    pad = String.duplicate(" ", indent)
    top = pad <> "╭" <> String.duplicate("─", width) <> "╮"
    side = pad <> "│"

    lines
    |> Enum.take(bottom)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce_while(:error, fn {line, i}, _acc ->
      cond do
        line == top -> {:halt, {:ok, i}}
        String.starts_with?(line, side) and String.ends_with?(line, "│") -> {:cont, :error}
        true -> {:halt, :error}
      end
    end)
  end

  # The boxes inside a dialog, each the list of its lines without the
  # box's border, trimmed.
  defp boxes(body) do
    body
    |> Enum.map(&String.trim/1)
    |> Enum.chunk_while(
      nil,
      fn line, box ->
        cond do
          is_nil(box) and String.starts_with?(line, "╭") -> {:cont, []}
          is_nil(box) -> {:cont, nil}
          String.starts_with?(line, "╰") -> {:cont, finish(box), nil}
          true -> {:cont, [inner(line) | box]}
        end
      end,
      fn
        nil -> {:cont, nil}
        _open -> {:cont, :unreadable, nil}
      end
    )
  end

  defp finish(box) do
    box = Enum.reverse(box)
    if Enum.any?(box, &(&1 == :unreadable)), do: :unreadable, else: box
  end

  # A line inside a box, without the box's border on either side.
  defp inner(line) do
    if String.starts_with?(line, "│") and String.ends_with?(line, "│") and
         String.length(line) >= 2,
       do: line |> String.slice(1..-2//1) |> String.trim(),
       else: :unreadable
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
