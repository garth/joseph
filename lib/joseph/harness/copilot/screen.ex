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
  safe and treats everything else as unsafe. A dialog that a key may
  answer (`permission/1`) must be drawn whole, every line of it in place,
  in a layout Copilot is known to use. The screen is not a stable
  interface; this is what Copilot CLI 1.0.108 draws.
  """

  alias Joseph.Harness.Tmux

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

  @doc """
  What the prompt holds, from a capture with its colours: `:empty`,
  `{:text, text}` with its rows as they show, or `:dialog` when the prompt
  is not on the screen.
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

  # The answer a dialog has marked, inside the dialog's box: `│ ❯ 1. Yes`.
  @chosen ~r/^[│\s]*❯\s*\d+\.\s+\S/u
  @first_option ~r/^\s*(?:❯\s*)?1\.\s+\S/u
  # A numbered answer, marked or not: `❯ 1. Yes`.
  @option ~r/^(❯\s*)?(\d+)\.\s+(.*\S)\s*$/u
  # A numbered answer as a line of a dialog holds it: the mark and a
  # space, or two spaces, then its number and its label.
  @option_row ~r/^(❯ |  )(\d+)\. (\S.*)$/u
  # Box lines: a line of a dialog with one of these outside a box inside
  # it cannot be read.
  @box_lines ~r/[\x{2500}-\x{257F}]/u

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

  This only reports what a person should see to; nothing is answered from
  it, so a dialog that is not drawn whole is still reported.
  """
  def waiting(screen) when is_binary(screen) do
    case dialog(screen) do
      %{chosen: {_n, _label}, rows: rows} ->
        lines = Enum.map(rows, &unbox/1)
        first = Enum.find_index(rows, &(String.trim(&1) =~ @option)) || length(rows)
        text = Enum.join(lines, "\n")
        %{kind: kind(text), message: question(Enum.take(lines, first), text)}

      _ ->
        loose_waiting(screen)
    end
  end

  # A dialog that is not drawn as a whole box at the bottom of the screen:
  # the first marked answer anywhere, and the question above it. Only ever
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
  The dialog Copilot shows at the bottom of the screen, read strictly, or
  `nil`.

  It is the box whose bottom border is the last line on the screen that
  is not blank. Every line from there up to its top border must be a line
  of the same box: the same indent and the same width as its borders,
  `│` at both ends and a space inside each. A line of any other width or
  shape before the top border, such as one left half drawn, means there
  is no dialog. Nothing outside the box is read, so an earlier dialog, or
  text drawn like one, higher up the screen counts for nothing. A map of:

    * `:title`, its first line, such as "Allow path access"
    * `:rows`, its lines without its border and the space inside it
    * `:parts`, what those lines are, in order, or `nil` when one of them
      cannot be read (see below)
    * `:options`, the numbered answers as `{number, label}`
    * `:chosen`, the answer that is marked, as `{number, label}`, or `nil`
      unless exactly one is

  The parts are `:blank`, `:rule` (a ruled line the width of the
  dialog), `{:text, text}` (lines of text one after another, joined by a
  space, as a paragraph wraps), `{:box, lines}` (a box inside the dialog,
  as wide as it, every line bordered, each line without its border and
  the space inside it, trailing spaces cut) and
  `{:option, marked?, number, label}`. A line that is none of these, such
  as an indented one, or one with a box line in it outside a box, leaves
  `:parts` `nil`.
  """
  def dialog(screen) when is_binary(screen) do
    lines = screen |> String.split("\n") |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))

    with :dialog <- state(screen),
         {bottom, indent, width} <- bottom_border(lines),
         {:ok, top} <- top_border(lines, bottom, indent, width) do
      rows =
        lines
        |> Enum.slice((top + 1)..(bottom - 1)//1)
        |> Enum.map(&String.slice(&1, (indent + 2)..-3//1))

      options =
        for row <- rows, [_, mark, n, label] <- [Regex.run(@option_row, row)] do
          {mark == @marker <> " ", String.to_integer(n), String.trim_trailing(label)}
        end

      %{
        title: rows |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != "")),
        rows: rows,
        parts: parts(rows, width - 2, []),
        options: for({_marked, n, label} <- options, do: {n, label}),
        chosen:
          case for({true, n, label} <- options, do: {n, label}) do
            [one] -> one
            _ -> nil
          end
      }
    else
      _ -> nil
    end
  end

  @hint "↑/↓ to navigate · enter to select · esc to cancel"
  @path_sentence ~r/\AThis action may (read|write|read or write) the following (path|paths) outside the paths currently allowed for this session\.\z/
  @symlink_note "Permission is checked against the resolved target shown after each arrow, not the symlink itself."
  @read_covers [
    "Read access covers this directory and its descendants:",
    "Read access covers these directories and their descendants:"
  ]
  @command_question "Do you want to run this command?"
  @command_refusal "No, and tell Copilot what to do differently (Esc to stop)"

  @doc """
  The permission dialog at the bottom of the screen, when every line of it
  can be read (see `dialog/1`) and it is drawn in a layout Copilot CLI
  1.0.108 uses for one, or `nil`:

    * `{:path, prompt}`, "Allow path access", where `prompt` has
      `:access` (the words for what it may do: "read", "write" or "read or
      write"), `:several` (whether it says "paths"), `:paths` (the lines of
      the box that names them), `:note` (whether it says that a link's
      target is what counts) and `:directories` (the lines of the box of
      folders that its third answer would let it read, or `nil` when there
      is none)
    * `{:command, prompt}`, a shell command, with `:title` (what the
      command is for) and `:command` (the lines of the box that holds it)
    * `{:other, prompt}`, any other dialog with a title, a ruled line, a
      first answer of "Yes" and a last that is a "No" Escape chooses, with
      `:title`

  Every `prompt` also has `:options` and `:chosen` as `dialog/1` gives
  them. Any line out of place, an answer that is not where the layout has
  it, or a box inside the dialog that is not drawn whole gives `nil`.
  """
  def permission(screen) when is_binary(screen) do
    with %{parts: [_ | _] = parts, options: options, chosen: chosen} <- dialog(screen),
         {kind, prompt} <- layout(parts) do
      {kind, Map.merge(prompt, %{options: options, chosen: chosen})}
    else
      _ -> nil
    end
  end

  # The layouts of the permission dialogs, as they read in parts.
  defp layout(parts), do: path_layout(parts) || command_layout(parts) || other_layout(parts)

  # "Allow path access": what it may do, the paths in a box, the note for
  # a link, the folders the third answer covers, and the answers.
  defp path_layout([
         {:text, "Allow path access"},
         :rule,
         {:text, sentence},
         :blank,
         {:box, paths},
         :blank | rest
       ]) do
    with [_, access, noun] <- Regex.run(@path_sentence, sentence),
         {note, rest} <- symlink_note(rest),
         {directories, rest} <- directories(rest),
         [{:text, "Do you want to allow this?"}, :blank | rest] <- rest,
         {:ok, labels} <- answers(rest),
         true <- labels == path_labels(noun, directories) do
      {:path,
       %{
         access: access,
         several: noun == "paths",
         paths: paths,
         note: note,
         directories: directories
       }}
    else
      _ -> nil
    end
  end

  defp path_layout(_parts), do: nil

  defp symlink_note([{:text, @symlink_note}, :blank | rest]), do: {true, rest}
  defp symlink_note(rest), do: {false, rest}

  defp directories([{:text, covers}, :blank, {:box, dirs}, :blank | rest])
       when covers in @read_covers,
       do: {dirs, rest}

  defp directories(rest), do: {nil, rest}

  defp path_labels(noun, directories) do
    these = if noun == "path", do: "this path", else: "these paths"

    ["Yes", "Yes, and remember #{these} for this session"] ++
      if(directories,
        do: [
          if(length(directories) == 1,
            do: "Yes, allow Copilot to read files in the listed directory for this session",
            else: "Yes, allow Copilot to read files in the listed directories for this session"
          )
        ],
        else: []
      ) ++ ["No (Esc)"]
  end

  # A shell command: what it is for as the title, any warning, the
  # command in a box, the question and the answers.
  defp command_layout([{:text, title}, :rule | rest]) do
    {before, rest} = Enum.split_while(rest, &(not match?({:box, _}, &1)))

    with true <- Enum.all?(before, &(&1 == :blank or match?({:text, _}, &1))),
         [{:box, command}, :blank, {:text, @command_question}, :blank | rest] <- rest,
         {:ok, ["Yes" | _] = labels} <- answers(rest),
         @command_refusal <- List.last(labels) do
      {:command, %{title: title, command: command}}
    else
      _ -> nil
    end
  end

  defp command_layout(_parts), do: nil

  defp other_layout([{:text, title}, :rule | rest]) do
    {_body, answers} = Enum.split_while(rest, &(not match?({:option, _, _, _}, &1)))

    with {:ok, ["Yes" | _] = labels} <- answers(answers),
         "No" <> _ = last <- List.last(labels),
         true <- String.ends_with?(last, ["(Esc)", "(Esc to stop)"]) do
      {:other, %{title: title}}
    else
      _ -> nil
    end
  end

  defp other_layout(_parts), do: nil

  # The answers that end a dialog, numbered from 1, then a blank line and
  # the hints: their labels.
  defp answers(parts) do
    case Enum.split_while(parts, &match?({:option, _, _, _}, &1)) do
      {[_, _ | _] = options, [:blank, {:text, @hint}]} ->
        numbers = for {:option, _marked, n, _label} <- options, do: n

        if numbers == Enum.to_list(1..length(options)),
          do: {:ok, for({:option, _marked, _n, label} <- options, do: label)},
          else: :error

      _ ->
        :error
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

  # The top border that matches the bottom one, with only whole lines of
  # the box between them.
  defp top_border(lines, bottom, indent, width) do
    pad = String.duplicate(" ", indent)
    top = pad <> "╭" <> String.duplicate("─", width) <> "╮"

    lines
    |> Enum.take(bottom)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce_while(:error, fn {line, i}, _acc ->
      cond do
        line == top -> {:halt, {:ok, i}}
        boxed?(line, pad, width) -> {:cont, :error}
        true -> {:halt, :error}
      end
    end)
  end

  # A whole line of a box `width` wide between its corners: `│`, a space,
  # what it holds, a space and `│`, after the box's indent.
  defp boxed?(line, pad, width) do
    String.length(line) == String.length(pad) + width + 2 and
      String.starts_with?(line, pad <> "│ ") and String.ends_with?(line, " │")
  end

  # The parts of a dialog's lines, each `width` wide, or nil (see `dialog/1`).
  defp parts([], _width, acc), do: Enum.reverse(acc)

  defp parts([row | rest], width, acc) do
    line = String.trim_trailing(row)

    cond do
      line == "" ->
        parts(rest, width, [:blank | acc])

      row == String.duplicate("─", width) ->
        parts(rest, width, [:rule | acc])

      row == "╭" <> String.duplicate("─", width - 2) <> "╮" ->
        case inner_box(rest, width, []) do
          {:ok, lines, rest} -> parts(rest, width, [{:box, lines} | acc])
          :error -> nil
        end

      match = Regex.run(@option_row, line) ->
        [_, mark, n, label] = match
        parts(rest, width, [{:option, mark == @marker <> " ", String.to_integer(n), label} | acc])

      line =~ @box_lines or String.starts_with?(line, " ") ->
        nil

      true ->
        case acc do
          [{:text, before} | acc] -> parts(rest, width, [{:text, before <> " " <> line} | acc])
          _ -> parts(rest, width, [{:text, line} | acc])
        end
    end
  end

  # The lines of a box inside a dialog, up to its bottom border, each as
  # wide as the dialog's lines and bordered.
  defp inner_box([], _width, _acc), do: :error

  defp inner_box([row | rest], width, acc) do
    cond do
      row == "╰" <> String.duplicate("─", width - 2) <> "╯" ->
        {:ok, Enum.reverse(acc), rest}

      boxed?(row, "", width - 2) ->
        inner_box(rest, width, [row |> String.slice(2..-3//1) |> String.trim_trailing() | acc])

      true ->
        :error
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
  # asks something, as one line. What is above the answers is masked
  # whole before it is cut, so that a private key whose first line is
  # above the cut is still found.
  defp question(above, _text) do
    paragraphs =
      above
      |> masked_lines()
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

  defp masked_lines(lines),
    do: lines |> Enum.join("\n") |> Joseph.Secrets.masked(rows: true) |> String.split("\n")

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
