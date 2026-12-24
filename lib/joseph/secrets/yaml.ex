defmodule Joseph.Secrets.Yaml do
  @moduledoc """
  Finds the member that holds the value of a name/value record in YAML,
  for `Joseph.Secrets.Scanner`, once a rule has found the one that holds
  the name (`- name: DB_PASSWORD`).

  The two belong together when they are members of one mapping, which the
  indentation says: they begin in the same column. So the lines before
  and after the name are read one by one. Those that are blank, a comment
  or deeper than the column are passed over, and a line that begins
  further to the left, begins another item of a list or holds the same
  member again ends the mapping. At most 60 lines are read each way, so a
  name costs a bounded amount of work.

  A text may show YAML with a mark before each line, as a diff (`+`) and
  a quotation (`>`) do. Those marks count as white space, and so does the
  `-` of a diff's removed lines when the name's own line begins with one.
  A record may also begin in the middle of a line, after the quote of a
  JSON string: its column is then that of the next line.
  """

  alias Joseph.Secrets.Scanner

  @lines 60

  # How much of a line is read: enough for its indentation and its key.
  @line_bytes 300

  # How much of the end of a line is searched for a record that begins in
  # its middle.
  @opened_bytes 2_000

  @line ~r/\A(?<in>(?:[ \t\\]|[+>|](?=[ \t+>|-]))*)(?<dash>(?:-[ \t]+)*)(?:(?<key>[A-Za-z_][\w.\/-]*)["']?[ \t]*:(?=[\s\\]|\z)(?<rest>.*))?/s
  @quoted_key ~r/\A(?<in>(?:[ \t\\]|[+>|](?=[ \t+>|-]))*)(?<dash>(?:-[ \t]+)*)\\*["'](?<key>[A-Za-z_][\w.\/-]*)\\*["'][ \t]*:(?=[\s\\]|\z)(?<rest>.*)/s

  # A value's member straight after the quote that opens a JSON string.
  @opened ~r/(?:["'`][ \t]*(?:-[ \t]+)?|[^\w-]-[ \t]+)\K(?i:value|val|content)[ \t]*:(?=\s|\z)/

  @values ~w(value val content)

  @doc """
  The member that holds the value of the record whose name's member is at
  the byte `at` and is called `key`, as `{at, column}`, or nil. `ctx`
  holds the text and the positions of its newlines, as the scanner has
  them.
  With `strict`, for a name that may be no secret's, a member with no
  value ends the mapping: its own mapping may have lost its indentation.
  """
  def value(%{text: text} = ctx, at, key, strict) do
    from = Scanner.line_start(ctx, at)
    before = binary_part(text, from, at - from)
    removed? = String.match?(before, ~r/\A-(?:-|[ \t]{2,})/)

    state = %{
      ctx: ctx,
      key: String.downcase(key),
      strict: strict,
      removed?: removed?,
      column: if(margin?(mark(before, removed?)), do: at - from)
    }

    down(state, Scanner.line_end(ctx, at), @lines) || up(state, from, before)
  end

  defp margin?(before),
    do: byte_size(before) <= @line_bytes and String.match?(before, ~r/\A[ \t\\+>|-]*\z/)

  @doc """
  The block under the line that holds the byte `at`: the lines that are
  blank or begin further to the right than `column`, as `{from, to}`, or
  nil when there are none.
  """
  def block(%{text: text} = ctx, at, column) do
    from = Scanner.line_start(ctx, at)
    removed? = text |> binary_part(from, at - from) |> String.match?(~r/\A-(?:-|[ \t]{2,})/)
    block(ctx, Scanner.line_end(ctx, at), column, removed?, nil)
  end

  defp block(%{text: text}, newline, _column, _removed?, span) when newline >= byte_size(text),
    do: span

  defp block(%{text: text} = ctx, newline, column, removed?, span) do
    from = newline + 1
    to = Scanner.line_end(ctx, from)
    line = text |> binary_part(from, to - from) |> mark(removed?)
    indent = indent(line)

    cond do
      blank?(line) ->
        block(ctx, to, column, removed?, span)

      indent > column ->
        start = if span, do: elem(span, 0), else: from + indent
        finish = from + byte_size(String.trim_trailing(line))
        block(ctx, to, column, removed?, {start, finish})

      true ->
        span
    end
  end

  ## Below the name

  defp down(%{ctx: %{text: text}}, newline, left)
       when newline >= byte_size(text) or left == 0,
       do: nil

  defp down(state, newline, left) do
    from = newline + 1
    to = Scanner.line_end(state.ctx, from)

    case read(state, from, to) do
      :skip ->
        down(state, to, left - 1)

      %{dash: dash, key: key, column: column} = line ->
        state = if state.column, do: state, else: %{state | column: column}

        cond do
          # A list's items may begin in the column of the list's own name.
          dash and line.indent >= state.column -> down(state, to, left - 1)
          dash or line.indent < state.column -> nil
          line.indent > state.column -> down(state, to, left - 1)
          key in @values -> {from + column, state.column}
          key == nil or key == state.key -> nil
          state.strict and line.empty? and not nested?(state, to) -> nil
          true -> down(state, to, left - 1)
        end
    end
  end

  # Whether the next line that is not blank belongs to the one above it.
  defp nested?(state, newline, left \\ @lines)

  defp nested?(%{ctx: %{text: text}}, newline, left)
       when newline >= byte_size(text) or left == 0,
       do: true

  defp nested?(state, newline, left) do
    to = Scanner.line_end(state.ctx, newline + 1)

    case read(state, newline + 1, to) do
      :skip -> nested?(state, to, left - 1)
      line -> line.dash or line.indent > state.column
    end
  end

  ## Above it

  # A name after a list item's dash is the first member of its mapping.
  defp up(state, from, before) do
    if state.column == nil or String.match?(mark(before, state.removed?), ~r/-[ \t]+\S*\z/),
      do: nil,
      else: up(state, from, @lines, nil)
  end

  defp up(_state, 0, _left, found), do: found
  defp up(_state, _from, 0, found), do: found

  defp up(state, below, left, found) do
    to = below - 1
    from = Scanner.line_start(state.ctx, to)

    case read(state, from, to) do
      :skip ->
        up(state, from, left - 1, found)

      %{column: column, key: key, dash: dash} = line ->
        cond do
          line.indent > state.column or (dash and line.indent == state.column) ->
            up(state, from, left - 1, found)

          # The first member of the mapping.
          dash and column == state.column ->
            if key in @values,
              do: {from + column, column},
              else: unless(key == state.key, do: found)

          line.indent < state.column or key == nil ->
            found || opened(state, from, to)

          # The value above belongs to the record before this one.
          key == state.key ->
            nil

          key in @values ->
            up(state, from, left - 1, {from + column, column})

          state.strict and line.empty? ->
            found

          true ->
            up(state, from, left - 1, found)
        end
    end
  end

  defp opened(state, from, to) do
    from = max(from, to - @opened_bytes)

    case Regex.scan(@opened, binary_part(state.ctx.text, from, to - from), return: :index) do
      [] -> nil
      found -> {from + (found |> List.last() |> hd() |> elem(0)), state.column}
    end
  end

  ## A line

  defp read(state, from, to) do
    line =
      state.ctx.text |> binary_part(from, min(to - from, @line_bytes)) |> mark(state.removed?)

    if blank?(line) or String.match?(line, ~r/\A[ \t\\+>|]*#/) do
      :skip
    else
      parts = Regex.named_captures(@quoted_key, line) || Regex.named_captures(@line, line)
      %{"in" => indent, "dash" => dash, "key" => key, "rest" => rest} = parts

      %{
        indent: byte_size(indent),
        dash: dash != "",
        column: byte_size(indent) + byte_size(dash),
        key: if(key != "", do: String.downcase(key)),
        empty?: blank?(rest)
      }
    end
  end

  defp blank?(line), do: String.match?(line, ~r/\A[\s\\+>|]*\z/)

  defp indent(line) do
    [{0, length}] = Regex.run(~r/\A(?:[ \t\\]|[+>|](?=[ \t+>|-]))*/, line, return: :index)
    length
  end

  # The `-` that marks a diff's removed line, as a space.
  defp mark("-" <> rest, true), do: " " <> rest
  defp mark(line, _removed?), do: line
end
