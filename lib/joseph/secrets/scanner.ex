defmodule Joseph.Secrets.Scanner do
  @moduledoc """
  The work of `Joseph.Secrets`, in the calling process and with no time
  limit: findings in a text, merged, and replaced by markers.

  A text that is one whole JSON document, an object or an array, is
  decoded and walked (`Joseph.Secrets.Json`), up to three levels of JSON
  inside JSON strings. Any other text is scanned as it is by the rules of
  `Joseph.Secrets.RuleSet`: the keywords say which rules run, each runs
  over the whole text with a match limit, and its findings are filtered
  as the rule says (entropy and allowlists for gitleaks rules; allowed
  values, a required shape and the lines after the match for Joseph's).
  Findings that overlap or touch are merged, and each is replaced by
  `[redacted]`, or `[private key redacted]` when it holds a private key.

  A rule that passes its match limit throws, and `mask/1` returns
  `{:error, :match_limit}`: the caller withholds the text.
  """

  alias Joseph.Secrets.{Json, Members, Rule, RuleSet, Yaml}

  @marker "[redacted]"
  @key_marker "[private key redacted]"

  # How deep JSON inside JSON strings is decoded. A string deeper than
  # this is scanned as text.
  @max_levels 3

  # The most work PCRE does for one match. Calibrated in the tests so the
  # worst inputs they hold pass with room to spare.
  @match_limit 5_000_000

  # From how many bytes on the rules run side by side, and how many at a
  # time.
  @parallel_from 100_000
  @parallel 4

  # A YAML block indicator, with its modifiers and an optional comment,
  # and what is left of the backslashes when JSON escaped its line break
  # twice.
  @block_indicator ~r/\A[|>][-+0-9]*[ \t\\]*(?:#.*)?\z/

  # A count or a flag (`3`).
  @count ~r/\A[0-9]{1,3}(?=[\s\\"'}]|\z)/

  @doc "The two markers a finding is replaced by."
  def markers, do: [@marker, @key_marker]

  @doc """
  The patterns run for each record, compiled for `Joseph.Secrets.RuleSet`,
  which keeps them in `ctx.set.scanner`.
  """
  def patterns, do: %{block_indicator: compiled(@block_indicator), count: compiled(@count)}

  @doc """
  `regex` compiled for `:re.run/3`. A pattern written in a module is kept
  in a form that has to be compiled again at each run, and `Regex` checks
  a pattern's version before each run, which together cost more than the
  run itself for a short line. So a pattern run at every line near a
  record is compiled once, kept with the rule set and run by `:re`.
  """
  def compiled(%Regex{} = regex) do
    {:ok, pattern} = :re.compile(Regex.source(regex), Regex.opts(regex))
    pattern
  end

  @doc """
  `text` with every finding replaced, as `{:ok, masked}`, or `{:error,
  reason}` when a rule passed its match limit. `level` is the level of
  JSON the text is at: -1 for a document the server made round data of
  its own (`Joseph.Secrets.mask_data/2`), whose wrapping takes none of the
  levels the data's own strings get.
  """
  def mask(text, level \\ 0) when is_binary(text) do
    {:ok, scan(valid(text), level)}
  catch
    {__MODULE__, reason} -> {:error, reason}
  end

  @doc """
  `text`, the rows of a screen, masked as `mask/1` masks it, and with it a
  secret that runs over from one row to the next.

  A program that draws its own screen breaks a word that is wider than
  its text area itself, and tmux, which joins the rows it wrapped, knows
  nothing of that. So the rows are read a second time with the break
  taken out wherever a word may go on: the first row ends in a word and
  reaches as far to the right as the second (or ends in a hyphen, where
  some programs break), and the second begins with one. The indentation
  and the border of a box go with the break. Of what the second reading
  finds, only what crosses a break or follows one in the same word
  counts, and it ends where the word does, so the rest of the row stays.
  """
  def mask_rows(text) when is_binary(text) do
    text = valid(text)

    if Json.document?(text),
      do: {:ok, scan(text, 0)},
      else: {:ok, replace(text, merge(spans(text) ++ row_spans(text) ++ column_spans(text)))}
  catch
    {__MODULE__, reason} -> {:error, reason}
  end

  @doc """
  Whether `text` can be left as it is without running a rule: it holds
  none of the rules' keywords and is not a JSON document, whose strings
  may hide a keyword behind JSON's escapes.
  """
  def quiet?(text) when is_binary(text) do
    String.valid?(text) and not Json.document?(text) and active(RuleSet.get(), text) == []
  end

  @doc false
  # A string of a JSON document at `level`, masked. Called back by
  # `Joseph.Secrets.Json`.
  def scan(text, level) do
    case level < @max_levels and Json.document?(text) and Json.mask(text, level + 1) do
      {:ok, masked} -> masked
      _ -> text_rules(text)
    end
  end

  @doc false
  # The same, or `:error` when a rule passed its match limit.
  def try_scan(text, level) do
    {:ok, scan(text, level)}
  catch
    {__MODULE__, _reason} -> :error
  end

  @doc "From how many bytes on a text's parts are scanned side by side."
  def parallel_from, do: @parallel_from

  @doc "How many of them at a time."
  def parallel, do: @parallel

  @doc false
  # `fun` of each item, a few at a time, each in a process of its own with
  # this one's heap limit. The processes are linked to this one, so the
  # end of its time ends them too, and one that passes its heap limit ends
  # this one.
  def side_by_side(items, fun) do
    max_heap = self() |> Process.info(:max_heap_size) |> elem(1)

    items
    |> Task.async_stream(
      fn item ->
        Process.flag(:max_heap_size, max_heap)

        try do
          {:found, fun.(item)}
        catch
          {__MODULE__, _reason} = thrown -> thrown
        end
      end,
      max_concurrency: @parallel,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.map(fn
      {:ok, {:found, found}} -> found
      {:ok, {__MODULE__, _reason} = thrown} -> throw(thrown)
    end)
  end

  @doc "Whether `name`, as a whole, is a secret's name (see `Joseph.Secrets.Rules.name_pattern/0`)."
  def secret_name?(name) when is_binary(name),
    do: :re.run(String.trim(name), RuleSet.get().name, [{:capture, :none}]) == :match

  @doc """
  Whether `name`, as a whole, is a short name of a password (`pw`, `pass`,
  `DB_PASS`; see `Joseph.Secrets.Rules.short_name_pattern/0`).
  """
  def short_name?(name) when is_binary(name),
    do: :re.run(String.trim(name), RuleSet.get().short_name, [{:capture, :none}]) == :match

  @doc """
  Whether `value`, under a short name or option, looks like a secret: it
  is not a number, a path or words with space between them (see
  `Joseph.Secrets.Rules.plain_value/0`).
  """
  def secret_value?(value) when is_binary(value),
    do: value != "" and not matches?(String.trim(value), RuleSet.get().plain_value)

  def secret_value?(_value), do: false

  @doc """
  Whether `value` is a secret beside the secret's name `name`, where the
  name may be a person's label (`{"label": "Token", "value": "12.4k
  left"}`) or one word of a pair (`["PASS", "FAIL"]`).

  Beside a variable's name (`DB_PASSWORD`, see
  `Joseph.Secrets.Rules.variable_name/0`) every value is, but another such
  name in capitals (`["DB_PASSWORD", "API_KEY"]`, a list of names). Beside
  any other, the value must look like one: it is no value
  `Joseph.Secrets.Rules.label_value/0` matches, nor, beside a word that
  may name something else (`PASS`, `TOKEN`), a word or an identifier.
  """
  def labelled_value?(name, value) when is_binary(name) and is_binary(value) do
    set = RuleSet.get()
    name = String.trim(name)
    value = String.trim(value)

    cond do
      value == "" -> false
      matches?(name, set.variable_name) -> not secret_variable?(value, set)
      matches?(value, set.label_value) -> false
      true -> not (matches?(name, set.weak_name) and matches?(value, set.word_value))
    end
  end

  def labelled_value?(_name, _value), do: false

  defp secret_variable?(value, set) do
    value == String.upcase(value) and matches?(value, set.variable_name) and
      (secret_name?(value) or short_name?(value))
  end

  @doc "Whether `value`, as a whole, is itself the name of an HTTP header (`Content-Type`)."
  def header_value?(value) when is_binary(value),
    do: matches?(String.trim(value), RuleSet.get().header_value)

  def header_value?(_value), do: false

  @doc """
  Whether `value`, under a session's name, looks like a token (see
  `Joseph.Secrets.Rules.token_value/0`).
  """
  def token_value?(value) when is_binary(value), do: matches?(value, RuleSet.get().token_value)
  def token_value?(_value), do: false

  @doc "Whether `name`, as a whole, is one under which every string is a cookie."
  def cookie_name?(name) when is_binary(name),
    do: :re.run(String.trim(name), RuleSet.get().cookie_name, [{:capture, :none}]) == :match

  @doc """
  Whether `name`, as a whole, is one whose string value is a secret: a
  cookie's or a session's (see `Joseph.Secrets.Rules.string_name_pattern/0`).
  """
  def string_secret_name?(name) when is_binary(name),
    do: :re.run(String.trim(name), RuleSet.get().string_name, [{:capture, :none}]) == :match

  @doc "Whether `arg`, as a whole, is a long option whose value is a secret (`--token`)."
  def secret_option?(arg) when is_binary(arg),
    do: :re.run(arg, RuleSet.get().option, [{:capture, :none}]) == :match

  @doc """
  Whether `arg`, as a whole, is a short option for a password (`--pass`,
  `-p`), whose value is a secret only when it looks like one.
  """
  def short_option?(arg) when is_binary(arg),
    do: :re.run(arg, RuleSet.get().short_option, [{:capture, :none}]) == :match

  @doc "Whether `name`, as a whole, is an Authorization header's."
  def header_name?(name) when is_binary(name),
    do: :re.run(String.trim(name), RuleSet.get().header, [{:capture, :none}]) == :match

  @doc "The scheme an Authorization header's `value` begins with, followed by credentials, or nil."
  def scheme(value) when is_binary(value) do
    case :re.run(value, RuleSet.get().scheme, [{:capture, :all_but_first, :binary}]) do
      {:match, [scheme]} -> scheme
      :nomatch -> nil
    end
  end

  defp text_rules(text), do: replace(text, spans(text))

  # What the rules find in `text`, merged.
  defp spans(text) do
    set = RuleSet.get()

    case active(set, text) do
      [] ->
        []

      indexes ->
        rules = Enum.map(indexes, &elem(set.rules, &1))
        view = unescape_breaks(text)
        ctx = %{set: set, text: view, newlines: newlines(view, rules)}

        views =
          views(ctx, [
            literal_breaks(text, view),
            unemphasise(view, false),
            unemphasise(view, true)
          ])

        for(ctx <- views, index <- indexes, do: {ctx, index})
        |> Kernel.++(numbered(ctx, rules, indexes))
        |> all_findings()
        |> merge()
    end
  end

  # The view of a text whose lines begin with their numbers, as a file is
  # read by `cat -n` or an agent's tool and searched by `grep -n`, with
  # the numbers written as spaces, and the rules for records to run over
  # it. A record's members are found by their indentation, or by what is
  # between them, and the numbers are in the way of both. Only the record
  # rules read it: the others find what is on a line however it begins.
  defp numbered(ctx, rules, indexes) do
    view = ungutter(ctx.text)

    if view == ctx.text do
      []
    else
      ctx = %{ctx | text: view}
      for {rule, index} <- Enum.zip(rules, indexes), rule.record != nil, do: {ctx, index}
    end
  end

  # A line's number, as `cat -n` (`   12\t`), an agent's read tool
  # (`   12→`), `grep -n` (`12:`, `lib/a.yml-12-`), a compiler or a pager
  # (`12 |`, `12 │`) and a diff (`12 + `) print it before the line, with
  # a diff's `+` or a quotation's `>` after it. A number followed by
  # another after the colon or the dash is a time or a date, and stays. A
  # diff's `-` stays too: in YAML it may be a list's dash.
  @gutter ~r/^[ \t]*+(?:[^\s:]{1,200}?[:-])?[0-9]{1,7}(?:\\*+ ?\t|→|[ \t]*[|│][ \t]?|[:-](?![0-9])|[ \t]+(?=[+-][ \t]))(?:[ \t]*[+>](?=[ \t]))?/mu

  defp ungutter(text) do
    if Regex.match?(@gutter, text) do
      Regex.replace(@gutter, text, &String.duplicate(" ", byte_size(&1)))
    else
      text
    end
  end

  # What the rules find in the views of a text, as `{view, index}` pairs,
  # one by one, or for a large text a few at a time, each in a process of
  # its own. 1 MB of source takes one and a half seconds of work, and the
  # callers wait one second for a text.
  defp all_findings([{%{text: text}, _index} | _] = pairs)
       when byte_size(text) < @parallel_from do
    for {ctx, index} <- pairs, found <- findings(elem(ctx.set.rules, index), ctx), do: found
  end

  defp all_findings(pairs) do
    # The rules are not copied to each process: it reads them itself.
    pairs
    |> Enum.map(fn {ctx, index} -> {%{ctx | set: nil}, index} end)
    |> side_by_side(fn {ctx, index} ->
      set = RuleSet.get()
      findings(elem(set.rules, index), %{ctx | set: set})
    end)
    |> Enum.concat()
  end

  ## A screen's rows

  # What a program draws beside its text: a box's or a quotation's bar
  # before it, and a bar or a scrollbar after it.
  @bars "│┃║▏▎▍▌╎╏┆┇┊┋"
  @after_row "\\s*[#{@bars}|█▉▊▋▐▕░▒▓]?\\s*\\z"

  # A row that may hold the start or the rest of a broken word: the word
  # at its end, with what is drawn after it, and the word at its
  # beginning, after the indentation, any bar or mark (`>`, `❯`), and a
  # diff's line number and sign.
  @row_end Regex.compile!("[^\\s\"'`#{@bars}|█▉▊▋▐▕░▒▓]+(?=#{@after_row})", "u")
  @row_start Regex.compile!(
               "\\A[\\s#{@bars}⎿└❯>]*(?:(?:[0-9]{1,5}\\s+)?[+-]\\s+)?\\K[^\\s\"'`#{@bars}|]+",
               "u"
             )
  @row_border Regex.compile!(@after_row, "u")

  # A second row that begins with a name of its own (`user: bob`, `A=b`).
  # The `=` that ends a base64 text is none.
  @row_name ~r/\A[\w.-]+(?::(?:\s|\z)|=(?![=\s]|\z))/

  # The first column of a row with something else beside it.
  @column Regex.compile!("\\A[\\s#{@bars}⎿└]*[^\\s#{@bars}⎿└].*?(?=\\s{3,}\\S)", "u")

  # The longest line that is read as a screen's row, in bytes.
  @row_bytes 2_000

  # How far right a row must reach for its last word to be a broken one.
  @row_width 20

  # The least length of a broken word, both parts together, and the least
  # when its row reaches as far right as any row does and at least this
  # far, so that it was broken where the text area ends.
  @broken_word 16
  @short_word 8
  @full_width 40

  # A login code, which holds a dash.
  @broken_code ~r/(?:\A|[^A-Za-z0-9])[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}(?:[^A-Za-z0-9]|\z)/

  # What the rules find when the rows' broken words are whole, as spans of
  # `text`: a finding that crosses a break is cut into one for each row.
  defp row_spans(text), do: row_spans(text, String.split(text, "\n"))

  # The same with only the first column of each row read, for a program
  # that draws another beside its text, when a row has one.
  defp column_spans(text) do
    rows = String.split(text, "\n")
    columns = Enum.map(rows, &first_column/1)
    if columns == rows, do: [], else: row_spans(text, Enum.zip(rows, columns))
  end

  defp first_column(row) when byte_size(row) > @row_bytes, do: row

  defp first_column(row) do
    case Regex.run(@column, row) do
      [column] -> column
      nil -> row
    end
  end

  defp row_spans(text, rows) do
    case breaks(rows) do
      [] ->
        []

      breaks ->
        {parts, at} =
          Enum.reduce(breaks, {[], 0}, fn %{from: from, to: to}, {parts, at} ->
            {[binary_part(text, at, from - at) | parts], to}
          end)

        joined = [binary_part(text, at, byte_size(text) - at) | parts]

        # Where each break was, in the joined text, with the bytes taken
        # out before it.
        {breaks, _taken} =
          Enum.map_reduce(breaks, 0, fn break, taken ->
            {Map.merge(break, %{at: break.from - taken, before: taken}),
             taken + break.to - break.from}
          end)

        joined
        |> Enum.reverse()
        |> IO.iodata_to_binary()
        |> spans()
        |> Enum.flat_map(&row_span(&1, breaks))
    end
  end

  defp row_span({from, to, marker}, breaks) do
    crossed = Enum.filter(breaks, &(from < &1.at and to > &1.at))
    begun = Enum.find(breaks, &(from >= &1.at and from < &1.at + &1.word))

    # Where the finding begins, in `text`: in a word that goes on from the
    # row before, or in the row above the first break it crosses.
    start =
      case {begun, crossed} do
        {%{} = begun, _crossed} -> from + begun.before + begun.to - begun.from
        {nil, [first | _]} -> from + first.before
        {nil, []} -> nil
      end

    case crossed do
      _ when is_nil(start) ->
        []

      [] ->
        [{start, start + to - from, marker}]

      crossed ->
        for {from, to} <- row_parts(start, to, crossed), to > from, do: {from, to, marker}
    end
  end

  # The finding's part in each row, up to the end of the broken word. It
  # goes on past a row only when the word is all the row holds, and never
  # into a row that begins with a name of its own.
  defp row_parts(start, _to, [%{named: true} = break | _]), do: [{start, break.from}]

  defp row_parts(start, to, [break | rest]) do
    case rest do
      [next | _] when next.at <= break.at + break.word ->
        [{start, break.from} | row_parts(break.to, to, rest)]

      _ ->
        [{start, break.from}, {break.to, break.to + min(to - break.at, break.word)}]
    end
  end

  # The breaks to take out: from the end of a row's last word to the start
  # of the next row's first, with that word's length and whether it is a
  # name.
  defp breaks(rows) do
    {rows, _at} =
      Enum.map_reduce(rows, 0, fn
        {row, column}, at -> {{column, at, width(column)}, at + byte_size(row) + 1}
        row, at -> {{row, at, width(row)}, at + byte_size(row) + 1}
      end)

    widest = rows |> Enum.map(&elem(&1, 2)) |> Enum.max()

    rows
    |> Enum.zip(Enum.drop(rows, 1))
    |> Enum.flat_map(fn {{row, at, width}, {next, next_at, next_width}} ->
      with true <- width >= @row_width and next_width > 0,
           [{last, last_length}] <- Regex.run(@row_end, row, return: :index),
           [{first, first_length}] <- Regex.run(@row_start, next, return: :index),
           last_word = binary_part(row, last, last_length),
           true <- String.ends_with?(last_word, "-") or width >= next_width,
           true <-
             token_like?(
               last_word,
               binary_part(next, first, first_length),
               width == widest and width >= @full_width
             ) do
        rest = binary_part(next, first, byte_size(next) - first)

        [
          %{
            from: at + last + last_length,
            to: next_at + first,
            word: first_length,
            named: Regex.match?(@row_name, rest)
          }
        ]
      else
        _ -> []
      end
    end)
  end

  # How many characters a row holds up to the end of its text, or 0 for a
  # line too long to be a screen's. A row with fewer bytes than
  # `@row_width` is too short to be broken, so its bytes will do.
  defp width(row) when byte_size(row) > @row_bytes, do: 0
  defp width(row) when byte_size(row) < @row_width, do: byte_size(row)
  defp width(row), do: @row_border |> Regex.replace(row, "") |> String.length()

  # Whether two parts can be one token, a name or an address before it
  # included: long, with a digit or letters of both cases, and with no
  # punctuation of prose or code at the break. Where the text area ends
  # (`full?`) a word may be shorter and its password's punctuation may
  # stand at the break. A login code may be broken anywhere.
  defp token_like?(last, first, full?) do
    word = last <> first

    (byte_size(word) >= if(full?, do: @short_word, else: @broken_word) and
       (Regex.match?(~r/[\w+\/=%~-]\z|\S{20}\.\z/, last) or
          (full? and Regex.match?(~r/[!@#$^&*?]\z/, last))) and
       (Regex.match?(~r/\A[\w+\/=%~.@-]/, first) or
          (full? and Regex.match?(~r/\A[!#$^&*?]/, first))) and
       (word =~ ~r/[0-9]/ or (word =~ ~r/[a-z]/ and word =~ ~r/[A-Z]/))) or
      Regex.match?(@broken_code, word)
  end

  # The views of the text the rules run over: the text as written, the
  # text with backslashes read as they stand (`literal_breaks/2`) and,
  # when it has Markdown's underscores round a word, the text with them
  # taken out, and the same with the first underscore after a word kept.
  # All keep every byte where it was, so their findings are merged as
  # they are. A token may itself end with an underscore (a Google API
  # key's last character can be one): as written, it is followed by the
  # emphasis's own underscore, which the rule's end does not allow, and
  # with the emphasis taken out it loses its last character, so only the
  # third view holds it whole (`_AIza..._` + `_`).
  defp views(ctx, views) do
    [ctx | for(view <- Enum.uniq(views), view != ctx.text, do: %{ctx | text: view})]
  end

  # The text the rules read: each of JSON's escaped line breaks and tabs
  # (`\\n`, `\\r`, `\\t`, after any number of backslashes) written as a
  # space and the character itself, which keeps every byte where it was.
  # So a value ends at an escaped line break as at a real one, and a token
  # straight after `\\n` starts a word, as the patterns' `\\b` needs. A
  # break in JSON written into a JSON string (`\\\\n`) counts too, though
  # it may be a backslash and an `n`: what follows starts a word either
  # way, as it does after any backslash, and `literal_breaks/2` is for a
  # value that holds one.
  defp unescape_breaks(text, most \\ :any) do
    if String.contains?(text, ["\\n", "\\r", "\\t"]) do
      Regex.replace(~r/(?<!\\)(\\+)([nrt])/, text, fn
        all, run, _char when byte_size(run) > most -> all
        _all, run, char -> binary_part(run, 0, byte_size(run) - 1) <> " " <> break(char)
      end)
    else
      text
    end
  end

  # The text with its breaks of two backslashes or more left as they are,
  # when no JSON string holds them. The string whose break is written
  # `\\\\n` stands in quotes written `\\"`, one backslash fewer, and so on
  # up. With no such quote in the text, the `\\\\n` in
  # `password: Tr0ub\\\\nK9xyz` is a backslash and an `n` of the password,
  # escaped once, and the value goes on after it.
  defp literal_breaks(text, view) do
    ~r/(?<!\\)(\\{2,})[nrt]/
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.uniq()
    |> Enum.any?(fn [run] ->
      not Regex.match?(~r/(?<!\\)\\{#{byte_size(run) - 1}}["']/, text)
    end)
    |> if(do: unescape_breaks(text, 1), else: view)
  end

  # The text with Markdown's underscores round a word (`_x_`, `__x__`)
  # written as spaces, keeping every byte where it was, so that a token
  # in italics starts and ends a word as the patterns need. An underscore
  # inside a name (`snake_case`, `DB_PASS`) stays. Underscores round a
  # word in quotes count too, as in a JSON string (`"_x_"`). With
  # `keep_last`, the first of the underscores after a word stays, as a
  # token's own, which is why four may close a word (`___x_` + `___`).
  defp unemphasise(text, keep_last) do
    if String.contains?(text, "_") do
      Regex.replace(
        ~r/(?:(?<=\A|[\s(\[*>"'`])(_{1,3})(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])(_{1,4})(?=\z|[\s.,;:!?)\]*"'`\\]))/,
        text,
        fn
          _all, "", "_" <> rest when keep_last -> "_" <> String.duplicate(" ", byte_size(rest))
          all, _opening, _closing -> String.duplicate(" ", byte_size(all))
        end
      )
    else
      text
    end
  end

  defp break("n"), do: "\n"
  defp break("r"), do: "\r"
  defp break("t"), do: "\t"

  # The indexes of the rules whose keywords `text` holds, in order.
  defp active(set, text) do
    folded = RuleSet.fold(text)

    found = matched(folded, set.keywords)
    seen = with_contained(set, MapSet.new(), found)

    set
    |> hidden(folded, found, seen)
    |> Enum.flat_map(&Map.get(set.by_keyword, &1, []))
    |> Kernel.++(set.always)
    |> Enum.uniq()
    |> Enum.filter(&open?(elem(set.rules, &1), text))
    |> Enum.sort()
  end

  defp matched(text, pattern) do
    text
    |> :binary.matches(pattern)
    |> Enum.uniq_by(fn {at, length} -> binary_part(text, at, length) end)
    |> Enum.map(fn {at, length} -> binary_part(text, at, length) end)
  end

  defp with_contained(set, seen, found) do
    found
    |> Enum.flat_map(&[&1 | Map.get(set.contained, &1, [])])
    |> MapSet.new()
    |> MapSet.union(seen)
  end

  # `seen` with the keywords that began inside one of those `found`, whose
  # match hid them. They are looked for together, so one may hide another
  # in turn, and the search goes on until it finds no more.
  defp hidden(_set, _text, [], seen), do: seen

  defp hidden(set, text, found, seen) do
    found
    |> Enum.flat_map(&Map.get(set.prone, &1, []))
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(seen, &1))
    |> case do
      [] ->
        seen

      sought ->
        found = matched(text, sought)
        hidden(set, text, found, with_contained(set, seen, found))
    end
  end

  # A rule runs on a text that holds one of its keywords, or on every
  # text when it has none, and only then if the text as written holds its
  # gate, when it has one: a short pattern with no repeats of its own. So
  # a text in which no rule is open is quiet and is not scanned at all.
  defp open?(%{gate: nil}, _text), do: true

  defp open?(%{gate: gate}, text),
    do: :re.run(text, gate, [{:capture, :none}, {:match_limit, @match_limit}]) != :nomatch

  ## Gitleaks rules

  # A line-wide allowlist's patterns run once for each line and list,
  # however many matches the line holds: what they said is kept in `memo`.
  defp findings(%Rule{source: :gitleaks} = rule, ctx) do
    ctx.text
    |> run(rule.regex, :all)
    |> Enum.flat_map_reduce(%{}, &gitleaks_finding(rule, &1, ctx, &2))
    |> elem(0)
  end

  defp findings(%Rule{source: :joseph, record: form} = rule, ctx) when form in [:json, :yaml] do
    ctx.text
    |> run(rule.regex, rule.names)
    |> Enum.reduce({[], {:gb_trees.empty(), 0}}, fn values, acc ->
      rule.names |> Enum.zip(values) |> Map.new() |> record(rule, ctx, acc)
    end)
    |> elem(0)
  end

  defp findings(%Rule{source: :joseph} = rule, ctx) do
    ctx.text
    |> run(rule.regex, rule.names)
    |> Enum.reduce({[], 0}, fn values, {spans, covered} ->
      groups = Map.new(Enum.zip(rule.names, values))

      if query_parameter?(rule, groups, ctx.text) or no_record?(rule, groups, ctx.text) do
        {spans, covered}
      else
        found = joseph_spans(rule, groups, ctx)
        {more, covered} = extend(rule, groups, ctx, covered)
        covered = Enum.reduce(found, covered, fn {_from, to, _marker}, acc -> max(to, acc) end)
        {more ++ found ++ spans, covered}
      end
    end)
    |> elem(0)
  end

  # Whether the name a rule matched (`nm`) is a parameter of an address's
  # query (`?token=abc`, `&access_token=abc`), which the rule leaves to the
  # query rule: the name characters before it lead back to `?` or `&`.
  defp query_parameter?(%Rule{query: :skip}, %{"nm" => {at, _length}}, text) when at > 0 do
    case name_start(text, at, 64) do
      0 -> false
      start -> :binary.at(text, start - 1) in [??, ?&]
    end
  end

  defp query_parameter?(_rule, _groups, _text), do: false

  # The value of the record one of whose members a rule found, where its
  # name is a secret's, with the spans the values found so far take (see
  # `taken?/2`): a value inside one of them adds nothing.
  defp record(%{"nk" => {at, _length}} = groups, %Rule{record: :yaml} = rule, ctx, acc) do
    {key, name} = {group(groups, "nk", ctx.text), group(groups, "pn", ctx.text)}

    if Json.secret_record?(key, name) do
      variable? = matches?(name, ctx.set.variable_name)

      ctx
      |> Yaml.values(at, key, not variable?)
      |> Enum.reduce(acc, &yaml_value(rule, {key, name, variable?}, &1, ctx, &2))
    else
      acc
    end
  end

  defp record(%{"nk" => _, "at" => {at, _length}} = groups, rule, ctx, acc) do
    {key, name} = {group(groups, "nk", ctx.text), group(groups, "pn", ctx.text)}

    # Every value of the object, up to where another record begins: the
    # first may be empty, `null` or a description of the one after it.
    if Json.secret_record?(key, name) do
      ctx.text
      |> Members.following(at)
      |> Stream.take_while(fn {member, _at} -> member != String.downcase(key) end)
      |> Stream.filter(fn {member, _at} -> Json.value_member?(member) end)
      |> Enum.reduce(acc, fn {value_key, value_at}, acc ->
        json_value(rule, {key, name, value_key}, value_at, ctx, acc)
      end)
    else
      acc
    end
  end

  defp record(%{"vk" => _, "at" => {at, _length}} = groups, rule, ctx, {_spans, taken} = acc) do
    value_key = group(groups, "vk", ctx.text)

    if taken?(at, taken), do: acc, else: value_first(rule, ctx, acc, at, value_key)
  end

  defp record(_groups, _rule, _ctx, acc), do: acc

  # A record whose value comes first: the name among the members after it.
  defp value_first(rule, ctx, acc, at, value_key) do
    ctx.text
    |> Members.following(at)
    |> Stream.take_while(fn {member, _at} -> member != String.downcase(value_key) end)
    |> Enum.find_value(acc, fn {key, name_at} ->
      with true <- Json.name_member?(key),
           %{} = groups <- match_at(ctx.text, ctx.set.record_name, name_at),
           name = group(groups, "pn", ctx.text),
           {_, _} = found when found != acc <-
             json_value(rule, {key, name, value_key}, at, ctx, acc) do
        found
      else
        _ -> nil
      end
    end)
  end

  defp json_value(rule, {key, name, value_key}, at, ctx, {spans, taken} = acc) do
    with false <- taken?(at, taken),
         %{} = groups <- match_at(ctx.text, ctx.set.record_values.json, at),
         [_ | _] = found <- joseph_spans(rule, groups, ctx),
         value = Enum.find_value(rule.secret, "", &group(groups, &1, ctx.text)),
         true <- Json.record?(key, name, value_key, value) do
      {found ++ spans, take(taken, found)}
    else
      _ -> acc
    end
  end

  # The spans the values of records take, as a tree of the spans that do
  # not overlap, by where each begins, so that whether a byte lies inside
  # one costs a lookup and not a pass over them all, and how far they
  # reach, past which nothing is taken. A record nested in another may
  # come after it in the text and still hold its own value before the
  # outer one's, so what counts is whether the byte is inside a span.
  defp taken?(at, {_tree, covered}) when at >= covered, do: false

  defp taken?(at, {tree, _covered}) do
    case :gb_trees.smaller(at + 1, tree) do
      {_from, to} -> at < to
      :none -> false
    end
  end

  defp take(taken, found) do
    Enum.reduce(found, taken, fn {from, to, _marker}, {tree, covered} ->
      tree =
        if from >= covered,
          do: :gb_trees.enter(from, to, tree),
          else: take(tree, from, to)

      {tree, max(covered, to)}
    end)
  end

  defp take(taken, from, to) do
    {from, to, taken} =
      case :gb_trees.smaller(from + 1, taken) do
        {before, last} when last >= from ->
          {before, max(to, last), :gb_trees.delete(before, taken)}

        _ ->
          {from, to, taken}
      end

    {to, taken} = swallow(taken, from, to)
    :gb_trees.insert(from, to, taken)
  end

  # The spans that begin inside `from..to`, merged into it.
  defp swallow(taken, from, to) do
    case :gb_trees.larger(from - 1, taken) do
      {next, last} when next <= to -> swallow(:gb_trees.delete(next, taken), from, max(to, last))
      _ -> {to, taken}
    end
  end

  defp yaml_value(rule, {key, name, variable?}, {at, column}, ctx, {spans, taken} = acc) do
    with false <- taken?(at, taken),
         %{} = value <- match_at(ctx.text, ctx.set.record_values.yaml, at),
         [{from, to, _marker} | _] = found <- yaml_spans(rule, value, column, ctx),
         text = binary_part(ctx.text, from, to - from),
         true <- Json.record?(key, name, group(value, "vk", ctx.text), text),
         true <- variable? or not count?(ctx, text) do
      {found ++ spans, take(taken, found)}
    else
      _ -> acc
    end
  end

  # The value of a member in YAML: what stands on its line, or the block
  # under it for a block indicator or an empty value.
  defp yaml_spans(rule, groups, column, ctx) do
    line = group(groups, "l", ctx.text)

    if line == nil or
         :re.run(String.trim(line), ctx.set.scanner.block_indicator, [{:capture, :none}]) ==
           :match do
      {at, _length} = groups["vk"]

      case {joseph_spans(rule, groups, ctx), Yaml.block(ctx, at, column)} do
        {[], {from, to}} -> [{from, to, rule.marker}]
        {found, _block} -> found
      end
    else
      joseph_spans(rule, groups, ctx)
    end
  end

  # A count or a flag (`3`), which is no password beside a name that may
  # be a thing's own (`name: secret`).
  defp count?(ctx, value),
    do: :re.run(value, ctx.set.scanner.count, [{:capture, :none}]) == :match

  # What `pattern` matches at the byte `at`, as the span of each group.
  defp match_at(text, {regex, names}, at) do
    options = [
      :anchored,
      {:offset, at},
      {:capture, names, :index},
      {:match_limit, @match_limit},
      :report_errors
    ]

    case :re.run(text, regex, options) do
      {:match, values} -> Map.new(Enum.zip(names, values))
      :nomatch -> nil
      {:error, reason} -> throw({__MODULE__, reason})
    end
  end

  # Whether what a record rule found is no secret's record, by its name
  # and by its value (`Joseph.Secrets.Json.record?/4`).
  # With no quotes round either (`:plain`) the two may be words of a
  # sentence, so the value must look like a secret.
  defp no_record?(%Rule{record: form} = rule, groups, text) when form in [:pair, :plain] do
    value = Enum.find_value(rule.secret, "", &group(groups, &1, text))
    name = group(groups, "pn", text)

    not Json.record?(group(groups, "nk", text), name, group(groups, "vk", text), value) or
      (form == :plain and not labelled_value?(name, value))
  end

  defp no_record?(_rule, _groups, _text), do: false

  defp group(groups, name, text) do
    case groups do
      %{^name => {at, length}} when at >= 0 and length > 0 -> binary_part(text, at, length)
      _ -> nil
    end
  end

  defp run(text, regex, capture) do
    options = [:global, {:capture, capture, :index}, {:match_limit, @match_limit}, :report_errors]

    case :re.run(text, regex, options) do
      {:match, matches} -> matches
      :nomatch -> []
      {:error, reason} -> throw({__MODULE__, reason})
    end
  end

  # A finding as gitleaks' detector makes one: the match without the
  # newlines at its ends; the secret is the rule's secret group, or the
  # first group that matched something, or the whole match; then the
  # entropy and the allowlists, global first.
  defp gitleaks_finding(rule, [whole | groups], ctx, memo) do
    match = trim_newlines(ctx.text, whole)
    {from, length} = secret_span(rule, match, groups)
    secret = binary_part(ctx.text, from, length)

    cond do
      length == 0 ->
        {[], memo}

      is_number(rule.entropy) and entropy(secret) <= rule.entropy ->
        {[], memo}

      true ->
        finding = {rule, match, secret, ctx}
        {global?, memo} = allowed?(ctx.set.global, :global, finding, memo)

        {own?, memo} =
          if global?, do: {true, memo}, else: allowed?(rule.allowlists, :rule, finding, memo)

        if own?, do: {[], memo}, else: {[{from, from + length, rule.marker}], memo}
    end
  end

  defp trim_newlines(text, {from, length}) do
    {from, length} = trim_leading(text, from, length)
    {from, trim_trailing(text, from, length, [?\n])}
  end

  defp trim_leading(text, from, length) when length > 0 do
    if :binary.at(text, from) == ?\n,
      do: trim_leading(text, from + 1, length - 1),
      else: {from, length}
  end

  defp trim_leading(_text, from, length), do: {from, length}

  defp trim_trailing(text, from, length, bytes) when length > 0 do
    if :binary.at(text, from + length - 1) in bytes,
      do: trim_trailing(text, from, length - 1, bytes),
      else: length
  end

  defp trim_trailing(_text, _from, length, _bytes), do: length

  defp secret_span(_rule, match, []), do: match

  defp secret_span(%Rule{secret_group: group}, {from, _length}, groups) when is_integer(group) do
    case Enum.at(groups, group - 1) do
      {at, length} when at >= 0 -> {at, length}
      _ -> {from, 0}
    end
  end

  defp secret_span(_rule, match, groups),
    do: Enum.find(groups, match, fn {at, length} -> at >= 0 and length > 0 end)

  @doc """
  The Shannon entropy of `text` as gitleaks measures it: counted by
  character, divided by the length in bytes.
  """
  def entropy(""), do: 0.0

  def entropy(text) do
    inverse = 1.0 / byte_size(text)

    text
    |> String.codepoints()
    |> Enum.frequencies()
    |> Enum.reduce(0.0, fn {_char, count}, acc ->
      frequency = count * inverse
      acc - frequency * :math.log2(frequency)
    end)
  end

  # Whether one of `lists` allows the finding, and the memo with what a
  # line-wide list said of the finding's line. `tag` tells the global
  # lists from the rule's own in the memo.
  defp allowed?(lists, tag, {_rule, _match, secret, _ctx} = finding, memo) do
    lists
    |> Enum.with_index()
    |> Enum.reduce_while({false, memo}, fn {list, index}, {false, memo} ->
      {regex?, memo} = regex_allowed?(list, {tag, index}, finding, memo)

      stopword? =
        list.stopwords != [] and String.contains?(String.downcase(secret), list.stopwords)

      allowed? =
        case list.condition do
          :or -> regex? or stopword?
          :and -> (list.regexes == [] or regex?) and (list.stopwords == [] or stopword?)
        end

      if allowed?, do: {:halt, {true, memo}}, else: {:cont, {false, memo}}
    end)
  end

  defp regex_allowed?(%{regexes: []}, _key, _finding, memo), do: {false, memo}

  defp regex_allowed?(%{target: :line} = list, key, {rule, match, secret, ctx}, memo) do
    {from, length} = match
    key = {key, line_start(ctx, from), line_end(ctx, from + length)}

    case memo do
      %{^key => regex?} ->
        {regex?, memo}

      _ ->
        text = target(list, rule, match, secret, ctx)
        regex? = Enum.any?(list.regexes, &matches?(text, &1))
        {regex?, Map.put(memo, key, regex?)}
    end
  end

  defp regex_allowed?(list, _key, {rule, match, secret, ctx}, memo) do
    text = target(list, rule, match, secret, ctx)
    {Enum.any?(list.regexes, &matches?(text, &1)), memo}
  end

  defp target(%{target: :secret}, _rule, _match, secret, _ctx), do: secret

  # The whole match, with the name before it that the loader cut from the
  # pattern (see `Joseph.Secrets.RuleSet`).
  defp target(%{target: :match}, rule, {from, length}, _secret, ctx) do
    start = name_start(ctx.text, from, rule.prefix)
    binary_part(ctx.text, start, from + length - start)
  end

  defp target(%{target: :line}, _rule, {from, length}, _secret, ctx) do
    first = line_start(ctx, from)
    last = line_end(ctx, from + length)
    binary_part(ctx.text, first, last - first)
  end

  defp name_start(_text, from, 0), do: from
  defp name_start(_text, 0, _left), do: 0

  defp name_start(text, from, left) do
    byte = :binary.at(text, from - 1)

    if byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?_, ?., ?-],
      do: name_start(text, from - 1, left - 1),
      else: from
  end

  # An allowlist pattern that cannot finish within the limit does not
  # allow the finding.
  defp matches?("", _regex), do: false

  defp matches?(text, regex),
    do:
      :re.run(text, regex, [{:capture, :none}, {:match_limit, @match_limit}, :report_errors]) ==
        :match

  ## Joseph's rules

  defp joseph_spans(rule, groups, ctx) do
    for name <- rule.secret,
        {at, length} = Map.get(groups, name, {-1, 0}),
        at >= 0 and length > 0,
        length = trim_trailing(ctx.text, at, length, [?\s, ?\t, ?\r]),
        length > 0,
        value = binary_part(ctx.text, at, length),
        keep?(rule, name, value, ctx, groups),
        near?(rule, name, value, {at, length}, ctx),
        do: {at, at + length, rule.marker}
  end

  # Whether a value is masked. A YAML block indicator is left, since the
  # block under it is what goes (see `extend/4`), and so is a value the
  # rule leaves alone: an empty one, one without the shape it requires,
  # one it rejects, or prose after an article.
  defp keep?(rule, name, value, ctx, groups \\ %{}) do
    required = required(rule.require, name)

    cond do
      name == "l" and Regex.match?(@block_indicator, value) -> false
      rule.allow == :empty and matches?(value, ctx.set.empty_values) -> false
      required != nil and not matches?(value, required) -> false
      rule.reject != nil and matches?(value, rule.reject) -> false
      prose?(rule, name, value, groups, ctx) -> false
      true -> true
    end
  end

  # Whether what stands near a value says it is the secret, for a rule
  # that asks (`:near`): one of its pairs matches the value and the text
  # around it. The text is put together once, and only for a value of a
  # shape that counts.
  defp near?(%Rule{near: nil}, _name, _value, _span, _ctx), do: true

  defp near?(%Rule{near: near}, name, value, span, ctx) do
    case for({shape, around} <- Map.get(near, name, []), near_match?(value, shape), do: around) do
      [] ->
        false

      patterns ->
        around = around(ctx, span)
        Enum.any?(patterns, fn all -> Enum.all?(all, &near_match?(around, &1)) end)
    end
  end

  defp near_match?(text, regex) do
    case :re.run(text, regex, [{:capture, :none}, {:match_limit, @match_limit}, :report_errors]) do
      :match -> true
      :nomatch -> false
      {:error, reason} -> throw({__MODULE__, reason})
    end
  end

  # How many bytes on either side of a value are looked at, and how many
  # lines beside its own that are neither blank nor a login code alone, of
  # which at most this many are passed over.
  @near_bytes 600
  @near_lines 3
  @near_codes 20

  # The lines round a value, trimmed and without the blank ones (a line of
  # backslashes, which a break in JSON leaves, is blank too), with a NUL
  # where the value stands.
  defp around(%{text: text, set: set}, {at, length}) do
    from = max(at - @near_bytes, 0)
    to = at + length

    before =
      text |> binary_part(from, at - from) |> valid_part() |> :binary.split("\n", [:global])

    rest =
      text
      |> binary_part(to, min(@near_bytes, byte_size(text) - to))
      |> valid_part()
      |> :binary.split("\n", [:global])

    {above, [own]} = Enum.split(before, -1)
    [own_rest | below] = rest

    lines =
      (above |> Enum.reverse() |> nearest(set) |> Enum.reverse()) ++
        [own <> <<0>> <> own_rest] ++ nearest(below, set)

    Enum.join(lines, "\n")
  end

  # The first lines that are not blank, up to the last that counts. In a
  # list of codes the codes do not, up to a number of them, so what stands
  # above the list is near each code in it.
  defp nearest(lines, set) do
    lines
    |> Stream.map(&trim_line/1)
    |> Stream.reject(&(&1 == ""))
    |> Enum.reduce_while({[], @near_lines, @near_codes}, fn line, {near, left, codes} ->
      cond do
        left == 0 -> {:halt, {near, left, codes}}
        codes > 0 and matches?(line, set.code_line) -> {:cont, {[line | near], left, codes - 1}}
        true -> {:cont, {[line | near], left - 1, codes}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # A line without the white space and backslashes at its ends.
  defp trim_line(line) do
    from = skip_padding(line, 0)
    binary_part(line, from, trim_trailing(line, from, byte_size(line) - from, ~c" \t\r\\"))
  end

  defp skip_padding(line, at) do
    if at < byte_size(line) and :binary.at(line, at) in ~c" \t\r\\",
      do: skip_padding(line, at + 1),
      else: at
  end

  # A cut through a character leaves bytes at the ends that are no text.
  defp valid_part(part),
    do: if(String.valid?(part), do: part, else: String.replace_invalid(part, ""))

  defp required(%{} = by_group, name), do: Map.get(by_group, name)
  defp required(require, _name), do: require

  # How far before a name an article is looked for: the word and the space
  # after it.
  @article_bytes 24

  defp prose?(%Rule{prose: nil}, _name, _value, _groups, _ctx), do: false

  defp prose?(%Rule{prose: prose}, "l", value, groups, ctx) do
    {name_at, _length} = Map.fetch!(groups, "nm")
    from = max(name_at - @article_bytes, 0)
    before = ctx.text |> binary_part(from, name_at - from) |> valid_part()

    matches?(value, prose) and matches?(before, ctx.set.article)
  end

  defp prose?(_rule, _name, _value, _groups, _ctx), do: false

  # The lines a match takes after its own: for a name whose value is
  # empty or a YAML block indicator, the block indented under it, or for
  # an empty value with nothing indented, the next line that is not blank
  # unless it names something of its own; for a header whose value ends
  # with a comma, the lines it goes on to. A match inside lines already
  # taken (a name inside a block) adds nothing: its block lies inside the
  # one taken. Returns the spans and how far the spans reach.
  defp extend(%Rule{extend: nil}, _groups, _ctx, covered), do: {[], covered}

  defp extend(rule, groups, ctx, covered) do
    case extension(rule, groups, ctx) do
      nil ->
        {[], covered}

      {_kind, at} when at < covered ->
        {[], covered}

      {kind, at} ->
        spans =
          for {from, to, _marker} = span <- lines_after(kind, at, ctx),
              keep?(rule, nil, binary_part(ctx.text, from, to - from), ctx),
              do: span

        {spans, Enum.reduce(spans, covered, fn {_from, to, _marker}, acc -> max(to, acc) end)}
    end
  end

  defp extension(rule, groups, ctx) do
    {empty_at, _} = Map.get(groups, "e", {-1, 0})

    {line_at, line_length} =
      Enum.find([groups["l"], groups["lq"]], {-1, 0}, &match?({at, _} when at >= 0, &1))

    line = if line_at >= 0, do: ctx.text |> binary_part(line_at, line_length) |> String.trim()

    cond do
      empty_at >= 0 ->
        {:empty, empty_at}

      line != nil and Regex.match?(@block_indicator, line) ->
        {:block, line_at}

      line != nil and rule.extend == :header and String.ends_with?(line, ",") ->
        {:continued, line_at}

      true ->
        nil
    end
  end

  defp lines_after(:continued, at, ctx), do: continued(line_end(ctx, at), ctx, nil)

  defp lines_after(kind, at, ctx) do
    indent = indent(ctx.text, line_start(ctx, at))

    case block(line_end(ctx, at), indent, ctx, nil) do
      {nil, next} when kind == :empty -> next_line(next, ctx)
      {nil, _next} -> []
      {{from, to}, _next} -> [{from, to, :plain}]
    end
  end

  # The lines after the newline at `newline` that are blank or indented
  # deeper than `indent`, as `{span, next}`: the span from the first
  # one's text to the last one's end, or nil, and the first line after
  # them that is neither, as `{from, to}`, or nil at the end of the text.
  defp block(newline, indent, ctx, span) do
    case next_line_at(newline, ctx) do
      nil ->
        {span, nil}

      {from, to} ->
        {start, finish} = trimmed(ctx.text, from, to)

        cond do
          start == finish -> block(to, indent, ctx, span)
          start - from > indent -> block(to, indent, ctx, widen(span, start, finish))
          true -> {span, {from, to}}
        end
    end
  end

  defp widen(nil, start, finish), do: {start, finish}
  defp widen({start, _finish}, _new_start, finish), do: {start, finish}

  defp next_line(nil, _ctx), do: []

  defp next_line({from, to}, ctx) do
    {start, finish} = trimmed(ctx.text, from, to)
    line = binary_part(ctx.text, from, to - from)

    if matches?(line, ctx.set.names_own), do: [], else: [{start, finish, :plain}]
  end

  defp continued(newline, ctx, span) do
    case next_line_at(newline, ctx) do
      nil ->
        span_list(span)

      {from, to} ->
        {start, finish} = trimmed(ctx.text, from, to)

        cond do
          start == finish ->
            span_list(span)

          String.ends_with?(binary_part(ctx.text, start, finish - start), ",") ->
            continued(to, ctx, widen(span, start, finish))

          true ->
            span_list(widen(span, start, finish))
        end
    end
  end

  defp span_list(nil), do: []
  defp span_list({from, to}), do: [{from, to, :plain}]

  # The line after the newline at `newline`, as `{from, to}`, where `to`
  # is its own newline or the end of the text.
  defp next_line_at(newline, ctx) do
    if newline >= byte_size(ctx.text),
      do: nil,
      else: {newline + 1, line_end(ctx, newline + 1)}
  end

  defp trimmed(text, from, to) do
    start = skip_blank(text, from, to)
    {start, start + trim_trailing(text, start, to - start, [?\s, ?\t, ?\r])}
  end

  defp skip_blank(text, at, to) when at < to do
    if :binary.at(text, at) in [?\s, ?\t], do: skip_blank(text, at + 1, to), else: at
  end

  defp skip_blank(_text, at, _to), do: at

  defp indent(text, from), do: skip_blank(text, from, byte_size(text)) - from

  # The positions of the text's newlines, for the rules that look at whole
  # lines, or nil when no rule that runs does.
  defp newlines(text, rules) do
    if Enum.any?(rules, &lines?/1) do
      text |> :binary.matches("\n") |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
    end
  end

  defp lines?(%Rule{extend: extend, record: record}) when extend != nil or record == :yaml,
    do: true

  defp lines?(%Rule{allowlists: lists}), do: Enum.any?(lists, &(&1.target == :line))

  @doc "Where the line that holds the byte `at` of a text with its `newlines` begins."
  def line_start(%{newlines: newlines}, at) do
    case last_before(newlines, at, 0, tuple_size(newlines)) do
      nil -> 0
      index -> elem(newlines, index) + 1
    end
  end

  @doc "The newline that ends the line that holds the byte `at`, or the end of the text."
  def line_end(%{newlines: newlines, text: text}, at) do
    case first_from(newlines, at, 0, tuple_size(newlines)) do
      nil -> byte_size(text)
      index -> elem(newlines, index)
    end
  end

  # The index of the last newline before `at`, by binary search.
  defp last_before(newlines, at, low, high) when low < high do
    middle = div(low + high, 2)

    if elem(newlines, middle) < at,
      do: last_before(newlines, at, middle + 1, high),
      else: last_before(newlines, at, low, middle)
  end

  defp last_before(_newlines, _at, 0, _high), do: nil
  defp last_before(_newlines, _at, low, _high), do: low - 1

  # The index of the first newline at or after `at`.
  defp first_from(newlines, at, low, high) when low < high do
    middle = div(low + high, 2)

    if elem(newlines, middle) >= at,
      do: first_from(newlines, at, low, middle),
      else: first_from(newlines, at, middle + 1, high)
  end

  defp first_from(newlines, _at, low, _high) when low < tuple_size(newlines), do: low
  defp first_from(_newlines, _at, _low, _high), do: nil

  ## Replacing

  defp merge(spans) do
    spans
    |> Enum.sort()
    |> Enum.reduce([], fn
      {from, to, marker}, [{first, last, kept} | rest] when from <= last ->
        [{first, max(to, last), if(marker == :key, do: :key, else: kept)} | rest]

      span, acc ->
        [span | acc]
    end)
    |> Enum.reverse()
  end

  defp replace(text, []), do: text

  defp replace(text, spans) do
    {parts, at} =
      Enum.reduce(spans, {[], 0}, fn {from, to, marker}, {parts, at} ->
        {[marker(marker), binary_part(text, at, from - at) | parts], to}
      end)

    [binary_part(text, at, byte_size(text) - at) | parts]
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp marker(:key), do: @key_marker
  defp marker(_plain), do: @marker

  defp valid(text) do
    if String.valid?(text), do: text, else: String.replace_invalid(text)
  end
end
