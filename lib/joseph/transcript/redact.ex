defmodule Joseph.Transcript.Redact do
  @moduledoc """
  The work of `Joseph.Transcript.redact/1`: obvious secrets taken out of a
  text, whether it is prose, a command, a log or JSON. Where it cannot
  tell where a secret ends, or which part of a value is secret, it takes
  out all of what might be.

  JSON is read by a parser of its own that knows where each value begins
  and ends, so each change is made in place and the rest of the text
  stays byte for byte as it was, numbers and spacing included. A text
  that is one JSON document, as a task's report is, is read that way
  whole. In any other text, each object or array that parses as JSON (a
  fragment) is read that way too. In JSON:

    * the value under a name that marks a secret is replaced whole: a
      string, a number, or an object or array with everything in it,
      member names included. Only an empty string, `null`, `true`,
      `false`, an empty object or array and a value already taken out
      stay. An Authorization header keeps its scheme. A name may also
      stand beside its value: in an array the item after a string that
      is a secret's name is its value (`["Authorization", "..."]`), and
      in an object whose `name` or `key` is a secret's name, so is the
      member `value` (`{"name": "DB_PASSWORD", "value": "..."}`).
    * every other string, member names included, is redacted as a text
      of its own, so nothing depends on how JSON escaped it.
    * a string that cannot be decoded is replaced whole.

  The rest of a text is read by rules. After a name that marks a secret
  and `=` or `:`, the value is taken out up to:

    * its closing quote, however deep JSON escaped the quotes, over as
      many lines as it takes, or the end of the text when it never closes
    * the end of the fragment that begins there, or the end of the line
      when a `{` or `[` begins no fragment
    * the end of the lines indented under the name, when nothing or a
      YAML `|` or `>` ends the line, or with nothing indented under it,
      the end of the next line that is not blank, unless that line names
      something of its own (`PORT=4000`, `port: 1`)
    * otherwise, after `:` or an `=` with space round it, as prose, YAML
      and code write them, the end of the line or a quote; after a bare
      `=`, as a shell or an address writes it, white space, punctuation
      that ends a value, or an escaped newline or quote.

  Nothing after such a name is kept as a reference: `$NAME` is taken out
  as a literal would be. An Authorization header loses every credential
  its scheme carries, a Digest header's parameters included. A private
  key goes from its BEGIN line to its END line, or to the end of the text
  when there is none. Tokens of a known shape and passwords in addresses
  go wherever they are.
  """

  @marker "[redacted]"
  @markers [@marker, "[private key redacted]"]
  @quoted_marker ~s("[redacted]")

  # How deep JSON is read. Anything deeper is read by the text rules.
  @max_depth 512

  # What ends a value with no quotes.
  @stops [?\s, ?\t, ?\n, ?\r, ?\f, ?\v, ?", ?', ?,, ?;, ?&, ?)]

  # Schemes an Authorization header names before its credentials. A first
  # word that is none of these may be the credential itself.
  @schemes ~w(basic bearer token digest negotiate ntlm hoba mutual vapid scram-sha-1
              scram-sha-256 dpop gnap privatetoken concealed oauth aws aws4-hmac-sha256
              apikey api-key key sso-key splunk sharedkey sharedkeylite signature hmac)

  # What a text must hold for any rule below to change it: the start of
  # JSON, a word in a name that marks a secret (`passw` for password and
  # passwd, `key` for API keys and names in capitals), or a part of a
  # scheme, an address or a token's shape. A text with none of these is
  # left as it is without reading it further, which is most of the strings
  # in a JSON document. A new rule must add what it needs here.
  @could_change ~r/[{\["]|key|token|secret|passw|authorization|bearer|:\/\/|gh[pousr]_|github_pat_|sk-ant-|akia|xox[abprs]-|eyJ/i

  @doc "`text` with obvious secrets replaced. See `Joseph.Transcript.redact/1`."
  def redact(text) when is_binary(text) do
    cond do
      not Regex.match?(@could_change, text) ->
        text

      true ->
        case document(text) do
          {:ok, redacted} -> redacted
          :error -> text_rules(text)
        end
    end
  end

  ## JSON

  # The text as one JSON document with its secrets taken out, or `:error`
  # when it is not one.
  defp document(text) do
    with {:ok, tree, to} <- parse(text, json_blanks_end(text, 0), 0),
         true <- json_blanks_end(text, to) == byte_size(text) do
      {:ok, splice(text, edits(text, tree))}
    else
      _ -> :error
    end
  end

  # The JSON value that begins at `at`, as `{:ok, tree, to}`, where `to` is
  # where it ends, or `{:error, at}` with where it went wrong. A tree is
  # `{:string, from, to}`, `{:scalar, from, to}`, `{:array, from, to,
  # items}` or `{:object, from, to, [{key, value}]}`. Strings are only
  # checked here, and decoded when they are walked.
  defp parse(text, at, depth) do
    case byte(text, at) do
      ?{ when depth < @max_depth ->
        members(text, json_blanks_end(text, at + 1), at, depth + 1, [])

      ?[ when depth < @max_depth ->
        items(text, json_blanks_end(text, at + 1), at, depth + 1, [])

      ?" ->
        string(text, at)

      ?t ->
        literal(text, at, "true")

      ?f ->
        literal(text, at, "false")

      ?n ->
        literal(text, at, "null")

      byte when byte == ?- or byte in ?0..?9 ->
        number(text, at)

      _other ->
        {:error, at}
    end
  end

  defp members(text, at, from, depth, acc) do
    case byte(text, at) do
      ?} when acc == [] ->
        {:ok, {:object, from, at + 1, []}, at + 1}

      ?" ->
        with {:ok, key, key_end} <- string(text, at),
             {:ok, colon} <- expect(text, json_blanks_end(text, key_end), ?:),
             {:ok, value, value_end} <- parse(text, json_blanks_end(text, colon + 1), depth) do
          acc = [{key, value} | acc]
          next = json_blanks_end(text, value_end)

          case byte(text, next) do
            ?, -> members(text, json_blanks_end(text, next + 1), from, depth, acc)
            ?} -> {:ok, {:object, from, next + 1, Enum.reverse(acc)}, next + 1}
            _other -> {:error, next}
          end
        end

      _other ->
        {:error, at}
    end
  end

  defp items(text, at, from, depth, acc) do
    if byte(text, at) == ?] and acc == [] do
      {:ok, {:array, from, at + 1, []}, at + 1}
    else
      with {:ok, item, item_end} <- parse(text, at, depth) do
        acc = [item | acc]
        next = json_blanks_end(text, item_end)

        case byte(text, next) do
          ?, -> items(text, json_blanks_end(text, next + 1), from, depth, acc)
          ?] -> {:ok, {:array, from, next + 1, Enum.reverse(acc)}, next + 1}
          _other -> {:error, next}
        end
      end
    end
  end

  defp expect(text, at, char) do
    if byte(text, at) == char, do: {:ok, at}, else: {:error, at}
  end

  defp string(text, at), do: string_end(text, at + 1, at)

  # A string ends at a quote that is not escaped. A raw control character,
  # a newline among them, means it is not JSON.
  defp string_end(text, at, from) do
    case :binary.match(text, string_stops(), scope: {at, byte_size(text) - at}) do
      :nomatch ->
        {:error, byte_size(text)}

      {stop, 1} ->
        case :binary.at(text, stop) do
          ?" -> {:ok, {:string, from, stop + 1}, stop + 1}
          ?\\ -> escape(text, stop, from)
          _control -> {:error, stop}
        end
    end
  end

  defp escape(text, at, from) do
    case byte(text, at + 1) do
      byte when byte in [?", ?\\, ?/, ?b, ?f, ?n, ?r, ?t] -> string_end(text, at + 2, from)
      ?u -> if hex?(text, at + 2, 4), do: string_end(text, at + 6, from), else: {:error, at}
      _other -> {:error, at}
    end
  end

  defp string_stops do
    case :persistent_term.get({__MODULE__, :string_stops}, nil) do
      nil ->
        pattern = :binary.compile_pattern(["\"", "\\" | Enum.map(0..31, &<<&1>>)])
        :persistent_term.put({__MODULE__, :string_stops}, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  defp hex?(text, at, count) do
    at + count <= byte_size(text) and
      Enum.all?(at..(at + count - 1), fn i ->
        byte(text, i) in ?0..?9 or byte(text, i) in ?a..?f or byte(text, i) in ?A..?F
      end)
  end

  defp literal(text, at, word) do
    if starts?(text, at, word),
      do: {:ok, {:scalar, at, at + byte_size(word)}, at + byte_size(word)},
      else: {:error, at}
  end

  defp number(text, from) do
    at = if byte(text, from) == ?-, do: from + 1, else: from

    with {:ok, at} <- integer_part(text, at),
         {:ok, at} <- fraction(text, at),
         {:ok, at} <- exponent(text, at) do
      {:ok, {:scalar, from, at}, at}
    end
  end

  defp integer_part(text, at) do
    case byte(text, at) do
      ?0 -> {:ok, at + 1}
      byte when byte in ?1..?9 -> {:ok, digits_end(text, at + 1)}
      _other -> {:error, at}
    end
  end

  defp fraction(text, at) do
    if byte(text, at) == ?., do: some_digits(text, at + 1), else: {:ok, at}
  end

  defp exponent(text, at) do
    if byte(text, at) in [?e, ?E] do
      sign? = byte(text, at + 1) in [?+, ?-]
      some_digits(text, if(sign?, do: at + 2, else: at + 1))
    else
      {:ok, at}
    end
  end

  defp some_digits(text, at) do
    to = digits_end(text, at)
    if to > at, do: {:ok, to}, else: {:error, at}
  end

  defp digits_end(text, at) do
    if byte(text, at) in ?0..?9, do: digits_end(text, at + 1), else: at
  end

  defp json_blanks_end(text, at) do
    if byte(text, at) in [?\s, ?\t, ?\n, ?\r], do: json_blanks_end(text, at + 1), else: at
  end

  # The changes that take the secrets out of a parsed value, as `{from, to,
  # replacement}`, in order.
  defp edits(text, {:object, _from, _to, members}) do
    # A secret may be named beside its value, as an environment variable
    # is in `{"name": "DB_PASSWORD", "value": "..."}`.
    named = named_secret(text, members)

    Enum.flat_map(members, fn {key, value} ->
      case decode(text, key) do
        {:ok, name} ->
          cond do
            secret_name?(name) -> secret_edits(text, name, value)
            named && String.downcase(name) == "value" -> secret_edits(text, named, value)
            true -> string_edits(key, name) ++ edits(text, value)
          end

        # A name that cannot be read may be a secret's.
        :error ->
          [replace(key) | secret_edits(text, "", value)]
      end
    end)
  end

  defp edits(text, {:array, _from, _to, items}), do: item_edits(text, items)

  defp edits(text, {:string, _from, _to} = node) do
    case decode(text, node) do
      {:ok, string} -> string_edits(node, string)
      :error -> [replace(node)]
    end
  end

  defp edits(_text, {:scalar, _from, _to}), do: []

  # In an array, a string that is a secret's name makes the item after it
  # its value, as in a list of header pairs, `[["Authorization", "..."]]`.
  defp item_edits(text, [{:string, _, _} = item, value | rest]) do
    case decode(text, item) do
      {:ok, name} ->
        if secret_name?(name),
          do: secret_edits(text, name, value) ++ item_edits(text, rest),
          else: string_edits(item, name) ++ item_edits(text, [value | rest])

      :error ->
        [replace(item) | item_edits(text, [value | rest])]
    end
  end

  defp item_edits(text, [item | rest]), do: edits(text, item) ++ item_edits(text, rest)
  defp item_edits(_text, []), do: []

  # The name of a secret that a `name` or `key` member names, if one does.
  defp named_secret(text, members) do
    Enum.find_value(members, fn
      {key, {:string, _, _} = value} ->
        with {:ok, label} <- decode(text, key),
             true <- String.downcase(label) in ["name", "key"],
             {:ok, name} <- decode(text, value),
             true <- secret_name?(name) do
          name
        else
          _ -> nil
        end

      _other ->
        nil
    end)
  end

  defp string_edits({:string, from, to}, string) do
    redacted = redact(string)
    if redacted == string, do: [], else: [{from, to, Jason.encode!(redacted)}]
  end

  # The value under a name that marks a secret goes whole, unless there is
  # nothing in it. An Authorization header keeps its scheme.
  defp secret_edits(text, name, {:string, from, to} = node) do
    case decode(text, node) do
      {:ok, value} when value == "" or value in @markers ->
        []

      {:ok, value} ->
        redacted = if authorization?(name), do: without_credentials(value), else: @marker
        if redacted == value, do: [], else: [{from, to, Jason.encode!(redacted)}]

      :error ->
        [replace(node)]
    end
  end

  defp secret_edits(text, _name, {:scalar, from, to} = node) do
    if binary_part(text, from, to - from) in ~w(null true false), do: [], else: [replace(node)]
  end

  defp secret_edits(_text, _name, {_kind, _from, _to, []}), do: []
  defp secret_edits(_text, _name, node), do: [replace(node)]

  defp replace(node), do: {elem(node, 1), elem(node, 2), @quoted_marker}

  defp without_credentials(value) do
    case credentials(value, 0, byte_size(value)) do
      nil -> value
      {from, _to, marker} -> binary_part(value, 0, from) <> marker
    end
  end

  # A string with no escapes is its bytes, when they are UTF-8.
  defp decode(text, {:string, from, to}) do
    inner = binary_part(text, from + 1, to - from - 2)

    cond do
      not String.contains?(inner, "\\") ->
        if String.valid?(inner), do: {:ok, inner}, else: :error

      true ->
        case Jason.decode(binary_part(text, from, to - from)) do
          {:ok, string} when is_binary(string) -> {:ok, string}
          _other -> :error
        end
    end
  end

  # `text` with each `{from, to, replacement}` made.
  defp splice(text, []), do: text

  defp splice(text, edits) do
    {parts, cursor} =
      edits
      |> Enum.sort()
      |> Enum.reduce({[], 0}, fn {from, to, new}, {parts, cursor} ->
        {[parts, binary_part(text, cursor, from - cursor), new], to}
      end)

    IO.iodata_to_binary([parts, binary_part(text, cursor, byte_size(text) - cursor)])
  end

  defp secret_name?(key) do
    Regex.match?(~r/(?:token|secret|password|passwd|api[_-]?key|authorization)$/i, key) or
      Regex.match?(~r/^[A-Z0-9_]*KEY$/, key)
  end

  defp authorization?(key), do: Regex.match?(~r/authorization$/i, key)

  ## Text

  defp text_rules(text) do
    text
    # Private keys in PEM form, to the END line or, with none, to the end.
    |> replace(
      ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----(?:.*?-----END [A-Z ]*PRIVATE KEY-----|.*)/s,
      "[private key redacted]"
    )
    |> structured()
    # A scheme and a credential with no header name in front.
    |> replace(
      ~r/(?:\b|(?<=\\[nrt]))(bearer\s+)[A-Za-z0-9._~+\/=-]{16,}/i,
      "\\1[redacted]"
    )
    # Credentials in an address.
    |> replace(~r{(\b[a-z][a-z0-9+.-]*://[^\s/:@]+:)[^\s/@]+@}i, "\\1[redacted]@")
    # Tokens that can be told by their shape: GitHub, Anthropic, AWS,
    # Slack, and JSON Web Tokens. Each may follow JSON's escaped newline
    # or tab, where no word boundary is.
    |> replace(~r/(?:\b|(?<=\\[nrt]))gh[pousr]_[A-Za-z0-9]{20,}/, @marker)
    |> replace(~r/(?:\b|(?<=\\[nrt]))github_pat_[A-Za-z0-9_]{20,}/, @marker)
    |> replace(~r/(?:\b|(?<=\\[nrt]))sk-ant-[A-Za-z0-9_-]{20,}/, @marker)
    |> replace(~r/(?:\b|(?<=\\[nrt]))AKIA[0-9A-Z]{16}\b/, @marker)
    |> replace(~r/(?:\b|(?<=\\[nrt]))xox[abprs]-[A-Za-z0-9-]{10,}/, @marker)
    |> replace(
      ~r/(?:\b|(?<=\\[nrt]))eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/,
      @marker
    )
  end

  defp replace(text, pattern, replacement), do: Regex.replace(pattern, text, replacement)

  # A name that marks a secret, then `=` or `:` (or `==`, `:=`, `=>` and the
  # like): an Authorization header,
  # a name that ends in token, secret, password or an API key in any case,
  # or a name in capitals that ends in KEY, as environment variables do.
  # The name may close a quote of its own, as a JSON key does, and may
  # follow JSON's escaped newline or tab.
  defp names do
    ~r/(?:\b|(?<=\\[nrt]))(?:((?i)[A-Za-z0-9_.-]*authorization)|((?i)[A-Za-z0-9_.-]*(?:token|secret|password|passwd|api[_-]?key))|([A-Z0-9_]*KEY))(\\*(?:["']|u0022|u0027))?([ \t]*[=:]{1,3}>?[ \t]*)/
  end

  # The fragments of JSON in the text, then the value after each name that
  # marks a secret, left to right. A name inside a fragment is the
  # fragment's, and its walk deals with it. A value that runs into a
  # fragment takes the whole of it.
  defp structured(text) do
    fragments = fragments(text)

    {taken, _cursor, _ahead} =
      names()
      |> Regex.scan(text, return: :index)
      |> Enum.reduce({[], 0, fragments}, fn [{start, length}, auth | rest],
                                            {taken, cursor, ahead} ->
        ahead = Enum.drop_while(ahead, fn {_from, to, _tree} -> to <= start end)
        [_name, _key_name, close, separator] = rest
        # After a colon or an equals sign with space round it, as prose,
        # YAML and code write them, a value may hold spaces.
        spaced? =
          String.match?(binary_part(text, elem(separator, 0), elem(separator, 1)), ~r/[: \t]/)

        found =
          if start >= cursor and not inside?(ahead, start) do
            if elem(auth, 0) >= 0,
              do: authorization(text, start, start + length, elem(close, 0) >= 0, ahead),
              else: value(text, start, start + length, spaced?, ahead)
          end

        case found do
          nil ->
            {taken, cursor, ahead}

          {from, to, marker} ->
            to = through(ahead, to)
            {[{from, to, marker} | taken], to, ahead}
        end
      end)

    taken = Enum.reverse(taken)

    fragment_edits =
      for {_from, _to, tree} <- untouched(fragments, taken), edit <- edits(text, tree), do: edit

    splice(text, fragment_edits ++ taken)
  end

  # The objects and arrays of JSON in a text, left to right, as `{from, to,
  # tree}`. Where one fails to parse, the search goes on from the place it
  # failed, so the text is read once; what it passed over is left to the
  # text rules.
  defp fragments(text), do: fragments(text, 0, [])

  defp fragments(text, at, found) do
    case :binary.match(text, ["{", "["], scope: {at, byte_size(text) - at}) do
      :nomatch ->
        Enum.reverse(found)

      {from, 1} ->
        case parse(text, from, 0) do
          {:ok, tree, to} -> fragments(text, to, [{from, to, tree} | found])
          {:error, failed} -> fragments(text, max(failed, from + 1), found)
        end
    end
  end

  defp inside?([{from, to, _tree} | _rest], at), do: from <= at and at < to
  defp inside?([], _at), do: false

  # Where a value that ends at `to` ends once it takes in every fragment
  # it runs into.
  defp through([{from, fragment_end, _tree} | rest], to) when from < to,
    do: through(rest, max(to, fragment_end))

  defp through(_fragments, to), do: to

  defp fragment_at([{at, to, _tree} | _rest], at), do: to
  defp fragment_at([{from, _to, _tree} | rest], at) when from < at, do: fragment_at(rest, at)
  defp fragment_at(_fragments, _at), do: nil

  # The fragments that no value taken out overlaps. Both lists are in order.
  defp untouched([], _taken), do: []
  defp untouched(fragments, []), do: fragments

  defp untouched(
         [{from, to, _tree} = fragment | rest] = fragments,
         [{t_from, t_to, _} | more] = taken
       ) do
    cond do
      t_to <= from -> untouched(fragments, more)
      to <= t_from -> [fragment | untouched(rest, taken)]
      true -> untouched(rest, taken)
    end
  end

  # The value of the name that runs from `start` to `at`, as `{from, to,
  # marker}`, quotes and all, or `nil` when there is nothing to take out:
  # no value, or a value already taken out.
  defp value(text, start, at, spaced?, fragments) do
    case opening(text, at) do
      :none ->
        unquoted(text, start, at, spaced?, fragments)

      {_kind, inner} = opener ->
        {content_end, to} = closing(text, opener)

        # What follows the closing quote with no break, as `"abc"def` in a
        # shell, is the same value.
        if content_end > inner and not kept?(text, inner),
          do: {at, unquoted_end(text, to), @marker}
    end
  end

  # After a separator with space or a colon in it, a value with no quotes
  # runs to the end of its line, or to a quote, which in JSON closes the
  # string it is in; where its words end is not known. After a bare `=`,
  # as a shell or an address writes it, it ends at white space.
  defp unquoted(text, start, at, spaced?, fragments) do
    case structure(text, at, fragments) do
      :none ->
        to = if spaced?, do: unquoted_end(text, at, [?\n, ?\r, ?"]), else: unquoted_end(text, at)

        cond do
          line_ends?(text, to) and to == at ->
            block(text, start, at) || next_line(text, at)

          line_ends?(text, to) and block_word?(binary_part(text, at, to - at)) ->
            block(text, start, at)

          to > at ->
            {at, to, @marker}

          true ->
            nil
        end

      found ->
        found
    end
  end

  # A value that is a fragment, or begins as one but does not parse, which
  # goes to the end of its line; `nil` for a value already taken out, and
  # `:none` for anything else.
  defp structure(text, at, fragments) do
    cond do
      kept?(text, at) -> nil
      to = fragment_at(fragments, at) -> {at, to, @marker}
      byte(text, at) in [?{, ?[] -> {at, line_end(text, at), @marker}
      true -> :none
    end
  end

  defp kept?(text, at), do: Enum.any?(@markers, &starts?(text, at, &1))

  defp starts?(text, at, prefix) do
    size = byte_size(prefix)
    at + size <= byte_size(text) and binary_part(text, at, size) == prefix
  end

  # A YAML block indicator before the end of a line: the value is the
  # block of lines under the name.
  defp block_word?(word), do: Regex.match?(~r/\A[|>][-+0-9]*\z/, word)

  # The next line that is not blank, when nothing follows a name on its
  # own line and nothing is indented under it: it may be the value. A line
  # that names something of its own, as `PORT=4000` in an environment file
  # or `port: 1` in YAML does, is not taken.
  defp next_line(text, at) do
    from = line_end(text, at) + 1

    case Regex.run(~r/\G(?:[ \t]*\r?\n)*[ \t]*([^\n]*)/, text,
           offset: min(from, byte_size(text)),
           return: :index
         ) do
      [_whole, {line_at, length}] when length > 0 ->
        line = binary_part(text, line_at, length)

        unless Regex.match?(
                 ~r/\A(?:[A-Z_][A-Z0-9_]*=|[A-Za-z_][A-Za-z0-9_.-]*:(?:[ \t]|\r?\z))/,
                 line
               ),
               do: {at, line_at + length, @marker}

      _none ->
        nil
    end
  end

  defp line_ends?(text, at) do
    case byte(text, at) do
      byte when byte in [?\s, ?\t, ?\r] -> line_ends?(text, at + 1)
      byte -> byte == ?\n
    end
  end

  # The lines after the one that holds `at` that are indented further than
  # the line where the name begins at `start`, as a YAML block is, or
  # `nil` when there are none.
  defp block(text, start, at) do
    base = indent(text, line_start(text, start))
    last = block_end(text, line_end(text, at), base, nil)
    if last, do: {at, last, @marker}
  end

  # `newline` is the end of a line. Blank lines go on with the block.
  defp block_end(text, newline, base, last) do
    if newline >= byte_size(text) do
      last
    else
      from = newline + 1
      to = line_end(text, from)

      cond do
        String.trim(binary_part(text, from, to - from)) == "" -> block_end(text, to, base, last)
        indent(text, from) > base -> block_end(text, to, base, to)
        true -> last
      end
    end
  end

  defp indent(text, at), do: blanks_end(text, at) - at

  defp line_start(text, at) do
    if at > 0 and byte(text, at - 1) != ?\n, do: line_start(text, at - 1), else: at
  end

  defp line_end(text, at) do
    case :binary.match(text, "\n", scope: {at, byte_size(text) - at}) do
      {newline, 1} -> newline
      :nomatch -> byte_size(text)
    end
  end

  # The credentials of an Authorization header whose name runs from
  # `start` and whose value begins at `at`. In a quoted value
  # (`"Authorization": "..."`), or inside a quoted string that opens just
  # before the name (`-H "Authorization: ..."`), they are everything up to
  # the closing quote, the scheme apart. Otherwise they are read as a
  # header gives them. `key?` says the name closed a quote of its own, so
  # a quote before it opened the name and not the header.
  defp authorization(text, start, at, key?, fragments) do
    enclosing = if key?, do: nil, else: opener_before(text, start)

    case opening(text, at) do
      {_kind, inner} = opener ->
        credentials(text, inner, elem(closing(text, opener), 0))

      :none when enclosing != nil ->
        {content_end, _to} = closing(text, put_elem(enclosing, 1, at))
        credentials(text, at, content_end)

      :none ->
        case structure(text, at, fragments) do
          :none -> header(text, at)
          found -> found
        end
    end
  end

  # Everything from `from` to `to` that is not a scheme the header names
  # first.
  defp credentials(text, from, to) do
    content = binary_part(text, from, to - from)

    case Regex.run(~r/\A([A-Za-z0-9-]+)[ \t]+/, content) do
      [spaced, scheme] ->
        if String.downcase(scheme) in @schemes,
          do: credential(text, from + byte_size(spaced), to),
          else: credential(text, from, to)

      nil ->
        credential(text, from, to)
    end
  end

  defp credential(text, from, to) do
    if to > from and not kept?(text, from), do: {from, to, @marker}
  end

  # A header's value, unquoted: a scheme and what follows it (a token, a
  # quoted string or a list of parameters, as a Digest header has), or a
  # credential with no scheme.
  defp header(text, at) do
    word_end = unquoted_end(text, at)
    word = binary_part(text, at, word_end - at)
    next = blanks_end(text, word_end)
    spaced? = next > word_end
    known? = String.downcase(word) in @schemes

    cond do
      word == "" ->
        nil

      spaced? and parameters?(text, next) ->
        # An unknown first word before parameters may be a credential, so
        # it goes with them.
        if known?,
          do: credential(text, next, parameters_end(text, next)),
          else: {at, parameters_end(text, next), @marker}

      known? and spaced? ->
        credential(text, next, token_end(text, next))

      known? ->
        nil

      spaced? and credential_like?(text, next) ->
        {at, token_end(text, next), @marker}

      true ->
        {at, word_end, @marker}
    end
  end

  defp credential_like?(text, at) do
    token = binary_part(text, at, unquoted_end(text, at) - at)
    Regex.match?(~r/\A[A-Za-z0-9._~+\/=:-]{8,}\z/, token) and Regex.match?(~r/[0-9+\/=:]/, token)
  end

  # Whether a parameter (`name=value`) begins at `at`.
  defp parameters?(text, at) do
    name_end = parameter_name_end(text, at)
    name_end > at and byte(text, blanks_end(text, name_end)) == ?=
  end

  # Where a list of parameters that begins at `at` ends: after the last
  # value, each quoted or not, with commas between them. A header may go
  # on over more lines after a comma.
  defp parameters_end(text, at) do
    equals = text |> blanks_end(parameter_name_end(text, at))
    value_end = token_end(text, blanks_end(text, equals + 1), [?\s, ?\t, ?\n, ?\r, ?", ?', ?,])
    comma = blanks_end(text, value_end)

    with ?, <- byte(text, comma),
         next = json_blanks_end(text, comma + 1),
         true <- parameters?(text, next) do
      parameters_end(text, next)
    else
      _ -> value_end
    end
  end

  defp parameter_name_end(text, at) do
    if byte(text, at) in ~c"!#$%&*+.^_`|~-" or alnum?(byte(text, at)),
      do: parameter_name_end(text, at + 1),
      else: at
  end

  # Where a token or a quoted string that begins at `at` ends. A
  # parameter's token may hold `;`, as AWS's list of signed headers does,
  # so it ends only at `stops`.
  defp token_end(text, at, stops \\ @stops) do
    case opening(text, at) do
      :none -> unquoted_end(text, at, stops)
      opener -> text |> closing(opener) |> elem(1)
    end
  end

  defp blanks_end(text, at) do
    if byte(text, at) in [?\s, ?\t], do: blanks_end(text, at + 1), else: at
  end

  ## Quotes

  # The quote a value opens with at `at`, if any, as `{kind, inner}`, where
  # `inner` is where its content begins. A double quote may be escaped any
  # number of times, by backslashes or as `\u0022`.
  defp opening(text, at) do
    run = backslashes(text, at)
    quote_at = at + run

    cond do
      byte(text, quote_at) == ?" -> {{:double, run}, quote_at + 1}
      run > 0 and starts?(text, quote_at, "u0022") -> {{:unicode, run}, quote_at + 5}
      byte(text, quote_at) == ?' -> {:single, quote_at + 1}
      true -> :none
    end
  end

  # The quote just before `at`, which a header's name may stand inside.
  defp opener_before(text, at) do
    cond do
      at >= 1 and byte(text, at - 1) == ?" ->
        {{:double, backslashes_before(text, at - 1)}, at}

      at >= 1 and byte(text, at - 1) == ?' ->
        {:single, at}

      at >= 6 and binary_part(text, at - 5, 5) == "u0022" and byte(text, at - 6) == ?\\ ->
        {{:unicode, backslashes_before(text, at - 5)}, at}

      true ->
        nil
    end
  end

  # Where a quoted value's content ends and where the value ends, after
  # its closing quote. A quote that never closes runs to the end of the
  # text, over as many lines as there are: where the value ends is not
  # known, so all of it goes.
  #
  # Each time text goes into a JSON string, a quote gains a backslash and
  # each backslash becomes two. A quote opened behind `k` backslashes is
  # closed by a quote behind `m` of them where `m` leaves `k` over when
  # divided by `2 * (k + 1)`: one more level of escaping leaves `k + 2`
  # over (an escaped quote inside the value), and a backslash that is part
  # of the value adds `2 * (k + 1)`.
  defp closing(text, {{:double, k}, inner}) do
    find_close(text, inner, "\"", fn at ->
      if rem(backslashes_before(text, at), 2 * (k + 1)) == k, do: {at - k, at + 1}
    end)
  end

  defp closing(text, {{:unicode, k}, inner}) do
    find_close(text, inner, "u0022", fn at ->
      m = backslashes_before(text, at)
      if m > 0 and rem(m, 2 * k) == rem(k, 2 * k), do: {at - k, at + 5}
    end)
  end

  # In single quotes nothing is escaped, and the closing quote is one
  # that ends a word, so that `'don't'` is one value.
  defp closing(text, {:single, inner}) do
    find_close(text, inner, "'", fn at ->
      unless word_byte?(byte(text, at + 1)), do: {at, at + 1}
    end)
  end

  defp find_close(text, from, pattern, closes) do
    size = byte_size(text)

    case :binary.match(text, pattern, scope: {from, size - from}) do
      :nomatch -> {size, size}
      {at, _length} -> closes.(at) || find_close(text, at + 1, pattern, closes)
    end
  end

  # Where a value with no quotes ends: at white space, a quote, a comma,
  # `;`, `&` or `)`, or at backslashes that escape a newline, a tab or a
  # quote, as JSON writes them.
  defp unquoted_end(text, at, stops \\ @stops) do
    case byte(text, at) do
      nil ->
        at

      ?\\ ->
        after_run = at + backslashes(text, at)
        if escape?(text, after_run), do: at, else: unquoted_end(text, after_run, stops)

      byte ->
        if byte in stops, do: at, else: unquoted_end(text, at + 1, stops)
    end
  end

  defp escape?(text, at) do
    byte(text, at) in [?n, ?r, ?t, ?", ?'] or
      Enum.any?(~w(u0022 u0027 u000a u000A u000d u000D u0009), &starts?(text, at, &1))
  end

  defp backslashes(text, at) do
    if byte(text, at) == ?\\, do: 1 + backslashes(text, at + 1), else: 0
  end

  defp backslashes_before(text, at) do
    if at >= 1 and byte(text, at - 1) == ?\\, do: 1 + backslashes_before(text, at - 1), else: 0
  end

  defp byte(text, at) when at >= 0 and at < byte_size(text), do: :binary.at(text, at)
  defp byte(_text, _at), do: nil

  defp alnum?(byte), do: byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9

  # A letter or digit of any script: a byte of a character beyond ASCII
  # counts as one.
  defp word_byte?(nil), do: false
  defp word_byte?(byte), do: alnum?(byte) or byte == ?_ or byte >= 128
end
