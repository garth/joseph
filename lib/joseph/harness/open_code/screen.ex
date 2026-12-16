defmodule Joseph.Harness.OpenCode.Screen do
  @moduledoc """
  Reads OpenCode's terminal UI, as tmux captures it, to tell whether text
  typed now would go into its composer, and what dialog it shows.

  OpenCode draws its composer near the bottom of the screen: lines that
  begin with `┃`, the last of them the footer with the agent, the model
  and the variant (`┃  Build · Claude Sonnet 4.5 Anthropic · high`), then
  a bottom border of `╹` and `▀`, as wide as the composer, and one status
  line. A sidebar may be drawn to the right of the composer, so only the
  columns inside the border are the composer's. The composer stays on the
  screen while a turn runs (the status line then says "esc interrupt"),
  and a message typed then is given to the agent in the same turn.

  A dialog, such as "△ Permission required", is drawn in the composer's
  place, with no border below it. So a message is typed only when the
  border and the footer are there and the composer above them is empty.
  Both are looked for only at the bottom of the screen, where OpenCode
  draws them: text in the conversation above that looks like a border,
  or says "Permission required", is not taken for either.

  As with the other harnesses, anything not known to be safe is taken
  as unsafe. The screen is not a stable interface; this is what OpenCode
  2.3.0 draws.
  """

  @border ~r/^\s*╹▀{10,}\s*$/u
  @bar "┃"

  # A control sequence: colours, bold, faint and the rest.
  @sequence ~r/\e\[[0-9;:?]*[A-Za-z]/

  @doc """
  What the bottom of the screen shows: `:prompt` when the composer is
  there and empty, `:draft` when it holds text nobody has sent, and
  `:dialog` when anything else has taken its place.
  """
  def state(screen) when is_binary(screen) do
    case composer(lines(screen)) do
      nil -> :dialog
      rows -> if Enum.all?(rows, &(&1 == "")), do: :prompt, else: :draft
    end
  end

  @doc """
  What a dialog on the screen asks, as `%{kind: kind, message: text}`, or
  `nil` when there is none. A permission question is the kind
  `"approval_prompt"`, with its title and what it is about.
  """
  def waiting(screen) when is_binary(screen) do
    lines = lines(screen)

    with nil <- composer(lines),
         index when is_integer(index) <- permission(lines) do
      about =
        lines
        |> Enum.drop(index + 1)
        |> Enum.map(&dialog_text/1)
        |> Enum.take_while(&(not String.contains?(&1, "Allow once")))
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")

      title =
        lines |> Enum.at(index) |> dialog_text() |> String.replace_prefix("△ ", "")

      message = if about == "", do: title, else: title <> ": " <> about
      %{kind: "approval_prompt", message: message}
    else
      _ -> nil
    end
  end

  @doc "The screen without its colours and other control sequences."
  def plain(text), do: String.replace(text, @sequence, "")

  defp lines(screen) do
    screen
    |> String.split("\n")
    |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))
  end

  # The index of the title of a permission dialog at the bottom of the
  # screen, or `nil`. The dialog's buttons ("Allow once") are its last
  # row but one, the folder after them; the title is the last above them.
  defp permission(lines) do
    case bottom(lines, 2) do
      {buttons, _line} ->
        if dialog_text(Enum.at(lines, buttons)) =~ ~r/^Allow once\b/u do
          lines
          |> Enum.take(buttons)
          |> Enum.with_index()
          |> Enum.filter(fn {line, _} ->
            bar?(line) and dialog_text(line) =~ ~r/^△ Permission required/u
          end)
          |> List.last()
          |> case do
            {_line, index} -> index
            nil -> nil
          end
        end

      nil ->
        nil
    end
  end

  # The line `from_end` lines up from the last one that is not blank, with
  # its index, or `nil`.
  defp bottom(lines, from_end) do
    lines
    |> Enum.with_index()
    |> Enum.reject(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.reverse()
    |> Enum.at(from_end - 1)
    |> case do
      {line, index} -> {index, line}
      nil -> nil
    end
  end

  # The text of each row of the composer above its footer, inside its
  # border, or `nil` when the composer is not on the screen. The border is
  # the last line but one that is not blank: only the status line is
  # drawn below it.
  defp composer(lines) do
    border =
      case bottom(lines, 2) do
        {index, line} -> if line =~ @border, do: {line, index}
        nil -> nil
      end

    with {line, index} when index >= 2 <- border,
         width = String.length(line),
         footer = Enum.at(lines, index - 1),
         true <- bar?(footer) and bar_text(footer) =~ ~r/ · /u do
      rows =
        lines
        |> Enum.take(index - 1)
        |> Enum.reverse()
        |> Enum.take_while(&bar?/1)
        |> Enum.map(&inside(&1, width))

      if rows == [], do: nil, else: rows
    else
      _ -> nil
    end
  end

  defp bar?(line), do: String.starts_with?(String.trim_leading(line), @bar)

  # A row's text inside the composer: after the bar and before the
  # border's last column.
  defp inside(line, width) do
    {before, _bar} = :binary.match(line, @bar)
    start = String.length(binary_part(line, 0, before)) + 1

    line
    |> String.slice(start, max(width - start, 0))
    |> String.trim()
  end

  # A dialog has no border to say how wide it is, and the sidebar may be
  # drawn beside it, so a row's text ends at the first wide gap after the
  # bar. A row with only the sidebar's text has a wide gap straight after
  # the bar, and so none.
  defp dialog_text(line) do
    after_bar =
      case String.split(line, @bar, parts: 2) do
        [_before, rest] -> rest
        [rest] -> rest
      end

    after_bar |> String.split(~r/\s{4,}/u, parts: 2) |> hd() |> String.trim()
  end

  defp bar_text(line) do
    if bar?(line),
      do: line |> String.trim_leading() |> String.replace_prefix(@bar, "") |> String.trim(),
      else: String.trim(line)
  end
end
