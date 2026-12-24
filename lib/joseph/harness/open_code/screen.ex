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
  Both are looked for only in the rows where OpenCode draws them: the
  bottom row of the screen is blank, and the status line (or a dialog's
  last row) is the one above it. Each must be one unbroken block of rows
  from there up. Text in the conversation that looks like a composer or
  a dialog is drawn above them and is not taken for either, whatever
  follows it.

  As with the other harnesses, anything not known to be safe is taken
  as unsafe. The screen is not a stable interface; this is what OpenCode
  2.3.0 draws.
  """

  @border ~r/^\s*╹▀{10,}\s*$/u
  @bar "┃"
  # What an empty composer says before the first message.
  @hint "Ask anything…"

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
  What the composer holds, from a capture with its colours: `:empty`,
  `{:text, text}` with its rows as they show, or `:dialog` when the
  composer is not on the screen.
  """
  def box(screen) when is_binary(screen) do
    case composer(lines(screen)) do
      nil ->
        :dialog

      rows ->
        text = rows |> Enum.reverse() |> Enum.join("\n") |> String.trim()
        if text == "" or String.starts_with?(text, @hint), do: :empty, else: {:text, text}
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
         {title, buttons} <- permission(lines) do
      # Masked as rows, before they are joined with spaces, so that a
      # token the dialog broke over two of them is found.
      about =
        lines
        |> Enum.slice((title + 1)..(buttons - 1)//1)
        |> Enum.map_join("\n", &dialog_text/1)
        |> Joseph.Secrets.masked(rows: true)
        |> String.split("\n")
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")

      title =
        lines |> Enum.at(title) |> dialog_text() |> String.replace_prefix("△ ", "")

      message = if about == "", do: title, else: title <> ": " <> about
      %{kind: "approval_prompt", message: message}
    else
      _ -> nil
    end
  end

  @doc "The screen without its colours and other control sequences."
  def plain(text), do: String.replace(text, @sequence, "")

  # The screen's rows, top to bottom, as plain text. tmux ends each row
  # with a newline, so the last one adds no row.
  defp lines(screen) do
    screen
    |> String.split("\n")
    |> then(fn rows -> if List.last(rows) == "", do: List.delete_at(rows, -1), else: rows end)
    |> Enum.map(&(&1 |> plain() |> String.trim_trailing()))
  end

  # The index of the screen's last row that OpenCode draws on. OpenCode
  # leaves the bottom row of the screen blank, and draws its composer or
  # dialog straight above it. Only that one blank row is passed over:
  # with more, what is at the bottom is not OpenCode's layout, and nothing
  # there is taken for it. A conversation, however it ends, is drawn above
  # the composer or the dialog, never in these rows.
  defp last_drawn(lines) do
    case Enum.reverse(lines) do
      ["" | [row | _]] when row != "" -> length(lines) - 2
      _ -> nil
    end
  end

  # The indices of the title and the buttons of a permission dialog at the
  # bottom of the screen, or `nil`. The dialog is one block of rows that
  # begin with the bar: its last row holds the folder, the one above it
  # the buttons ("Allow once"), and its title is the nearest row above
  # them, inside the same block, that says "△ Permission required". A
  # row without the bar ends the block, so a dialog's title in the
  # conversation above is never reached.
  defp permission(lines) do
    with last when is_integer(last) and last >= 2 <- last_drawn(lines),
         buttons = last - 1,
         true <- bar?(Enum.at(lines, last)),
         button_row = Enum.at(lines, buttons),
         true <- bar?(button_row) and dialog_text(button_row) =~ ~r/^Allow once\b/u,
         title when is_integer(title) <- title(lines, buttons - 1) do
      {title, buttons}
    else
      _ -> nil
    end
  end

  defp title(_lines, index) when index < 0, do: nil

  defp title(lines, index) do
    line = Enum.at(lines, index)

    cond do
      not bar?(line) -> nil
      dialog_text(line) =~ ~r/^△ Permission required/u -> index
      true -> title(lines, index - 1)
    end
  end

  # The text of each row of the composer above its footer, inside its
  # border, or `nil` when the composer is not on the screen. From the
  # bottom of what OpenCode draws: the status line, the border, the footer
  # with the agent and the model, and above it the composer's rows, every
  # one beginning with the bar, up to the first row that does not.
  defp composer(lines) do
    with last when is_integer(last) and last >= 3 <- last_drawn(lines),
         status = Enum.at(lines, last),
         true <- not bar?(status) and not (status =~ @border),
         border = Enum.at(lines, last - 1),
         true <- border =~ @border,
         width = String.length(border),
         footer = Enum.at(lines, last - 2),
         true <- bar?(footer) and bar_text(footer) =~ ~r/ · /u do
      rows =
        lines
        |> Enum.take(last - 2)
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
