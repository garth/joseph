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

  @patterns %{
    line: @line,
    quoted_key: @quoted_key,
    opened: @opened,
    removed: ~r/\A-(?:-|[ \t]{2,})/,
    margin: ~r/\A[ \t\\+>|-]*\z/,
    item: ~r/-[ \t]+\S*\z/,
    blank: ~r/\A[\s\\+>|]*\z/,
    skip: ~r/\A(?:[\s\\+>|]*\z|[ \t\\+>|]*#)/,
    indent: ~r/\A(?:[ \t\\]|[+>|](?=[ \t+>|-]))*/
  }

  @doc """
  The patterns this module runs, compiled for `Joseph.Secrets.RuleSet`,
  which keeps them in the scanner's `ctx.set.yaml`. A pattern written in
  a module is compiled again at every run, and these run at every line
  near a record's name.
  """
  def patterns, do: Map.new(@patterns, fn {name, regex} -> {name, Scanner.compiled(regex)} end)

  @doc """
  The members that may hold the value of the record whose name's member
  is at the byte `at` and is called `key` (`value`, `val`, `content`), as
  `{at, column}`, first those below the name and then those above it.
  A record may have more than one, the first empty or a description, so
  each is given. `ctx` holds the text and the positions of its newlines,
  as the scanner has them.
  With `strict`, for a name that may be no secret's, a member with no
  value ends the mapping: its own mapping may have lost its indentation.
  """
  def values(%{text: text} = ctx, at, key, strict) do
    re = ctx.set.yaml
    from = Scanner.line_start(ctx, at)
    before = binary_part(text, from, at - from)
    removed? = matches?(re.removed, before)

    state = %{
      ctx: ctx,
      re: re,
      key: String.downcase(key),
      strict: strict,
      removed?: removed?,
      column: if(margin?(re, mark(before, removed?)), do: at - from)
    }

    Enum.reverse(down(state, Scanner.line_end(ctx, at), @lines, [])) ++
      Enum.reverse(up(state, from, before))
  end

  defp margin?(re, before),
    do: byte_size(before) <= @line_bytes and matches?(re.margin, before)

  @doc """
  The block under the line that holds the byte `at`: the lines that are
  blank or begin further to the right than `column`, as `{from, to}`, or
  nil when there are none.
  """
  def block(%{text: text} = ctx, at, column) do
    from = Scanner.line_start(ctx, at)
    removed? = matches?(ctx.set.yaml.removed, binary_part(text, from, at - from))
    block(ctx, Scanner.line_end(ctx, at), column, removed?, nil)
  end

  defp block(%{text: text}, newline, _column, _removed?, span) when newline >= byte_size(text),
    do: span

  defp block(%{text: text} = ctx, newline, column, removed?, span) do
    from = newline + 1
    to = Scanner.line_end(ctx, from)
    line = text |> binary_part(from, to - from) |> mark(removed?)
    indent = indent(ctx.set.yaml, line)

    cond do
      blank?(ctx.set.yaml, line) ->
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

  # The values found are kept in `found`, the last first.
  defp down(%{ctx: %{text: text}}, newline, left, found)
       when newline >= byte_size(text) or left == 0,
       do: found

  defp down(state, newline, left, found) do
    from = newline + 1
    to = Scanner.line_end(state.ctx, from)

    case read(state, from, to) do
      :skip ->
        down(state, to, left - 1, found)

      %{dash: dash, key: key, column: column} = line ->
        state = if state.column, do: state, else: %{state | column: column}

        cond do
          # A list's items may begin in the column of the list's own name.
          dash and line.indent >= state.column -> down(state, to, left - 1, found)
          dash or line.indent < state.column -> found
          line.indent > state.column -> down(state, to, left - 1, found)
          key in @values -> down(state, to, left - 1, [{from + column, state.column} | found])
          key == nil or key == state.key -> found
          state.strict and line.empty? and not nested?(state, to) -> found
          true -> down(state, to, left - 1, found)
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
  # The values found are kept in `found`, the nearest first.
  defp up(state, from, before) do
    if state.column == nil or matches?(state.re.item, mark(before, state.removed?)),
      do: [],
      else: up(state, from, @lines, [])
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
            cond do
              key in @values -> [{from + column, column} | found]
              key == state.key -> []
              true -> found
            end

          line.indent < state.column or key == nil ->
            if found == [], do: opened(state, from, to), else: found

          # The values above belong to the record before this one.
          key == state.key ->
            []

          key in @values ->
            up(state, from, left - 1, [{from + column, column} | found])

          state.strict and line.empty? ->
            found

          true ->
            up(state, from, left - 1, found)
        end
    end
  end

  defp opened(state, from, to) do
    from = max(from, to - @opened_bytes)

    text = binary_part(state.ctx.text, from, to - from)

    case :re.run(text, state.re.opened, [:global, {:capture, :first, :index}]) do
      {:match, found} -> [{from + (found |> List.last() |> hd() |> elem(0)), state.column}]
      :nomatch -> []
    end
  end

  ## A line

  defp read(state, from, to) do
    line =
      state.ctx.text |> binary_part(from, min(to - from, @line_bytes)) |> mark(state.removed?)

    re = state.re

    if matches?(re.skip, line) do
      :skip
    else
      [{0, indent}, {_, dash}, key, {rest, _}] = quoted_key(re, line) || parts(re.line, line)

      %{
        indent: indent,
        dash: dash != 0,
        column: indent + dash,
        key: key(line, key),
        empty?: rest < 0 or blank?(re, binary_part(line, rest, byte_size(line) - rest))
      }
    end
  end

  # A key in quotes, on a line that has one.
  defp quoted_key(re, line) do
    if :binary.match(line, ["\"", "'"]) != :nomatch, do: parts(re.quoted_key, line)
  end

  # Where the indentation, the dashes, the key and the rest of a line are.
  defp parts(pattern, line) do
    case :re.run(line, pattern, [{:capture, ~w(in dash key rest), :index}]) do
      {:match, parts} -> parts
      :nomatch -> nil
    end
  end

  defp key(line, {at, length}) when at >= 0, do: downcase(binary_part(line, at, length))
  defp key(_line, _unmatched), do: nil

  # A key's letters are all ASCII.
  defp downcase(key),
    do: for(<<c <- key>>, into: "", do: <<if(c in ?A..?Z, do: c + 32, else: c)>>)

  defp blank?(re, line), do: matches?(re.blank, line)

  defp indent(re, line) do
    {:match, [{0, length}]} = :re.run(line, re.indent, [{:capture, :first, :index}])
    length
  end

  # The patterns are run as `:re` runs them: `Regex` checks the version of
  # each one before each run.
  defp matches?(pattern, text), do: :re.run(text, pattern, [{:capture, :none}]) == :match

  # The `-` that marks a diff's removed line, as a space.
  defp mark("-" <> rest, true), do: " " <> rest
  defp mark(line, _removed?), do: line
end
