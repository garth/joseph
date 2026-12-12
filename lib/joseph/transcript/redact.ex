defmodule Joseph.Transcript.Redact do
  @moduledoc """
  The work of `Joseph.Transcript.redact/1`: obvious secrets taken out of a
  text, whether it is prose, a command, a log or JSON.

  A text that is one JSON document, as a task's report is, is decoded and
  walked. A value under a name that marks a secret is replaced whole, and
  every other string, keys included, is redacted as a text of its own, so
  nothing depends on how JSON escaped it. The document is encoded again
  only when something was taken out, pretty printed if it was before;
  otherwise the text comes back as it was.

  Any other text is read by rules. The value after a name that marks a
  secret is not matched by a pattern: a scanner finds where it ends. A
  quoted value ends at its closing quote however deep the quotes are
  escaped (`\\"` once, `\\\\\\"` twice, or `\\u0022`), and escaped quotes
  inside it do not end it. A value in single quotes ends at a quote that
  ends a word, so an apostrophe inside it does not. A value with no
  quotes ends at white space, at punctuation that ends a value, or at an
  escaped newline or quote. An Authorization header loses every
  credential its scheme carries, a Digest header's parameters included.
  """

  @marker "[redacted]"

  # What ends a value with no quotes.
  @stops [?\s, ?\t, ?\n, ?\r, ?\f, ?\v, ?", ?', ?,, ?;, ?&, ?)]

  # Schemes an Authorization header names before its credentials. A first
  # word that is none of these may be the credential itself.
  @schemes ~w(basic bearer token digest negotiate ntlm hoba mutual vapid scram-sha-1
              scram-sha-256 dpop gnap privatetoken concealed oauth aws aws4-hmac-sha256
              apikey api-key key sso-key splunk sharedkey sharedkeylite signature hmac)

  @doc "`text` with obvious secrets replaced. See `Joseph.Transcript.redact/1`."
  def redact(text) when is_binary(text) do
    case document(text) do
      {:ok, redacted} -> redacted
      :error -> text_rules(text)
    end
  end

  ## JSON documents

  defp document(text) do
    case String.trim_leading(text) do
      <<first, _::binary>> when first in [?{, ?[, ?"] ->
        case Jason.decode(text, objects: :ordered_objects) do
          {:ok, value} ->
            case walk(value) do
              {_value, false} -> {:ok, text}
              {value, true} -> {:ok, Jason.encode!(value, pretty: String.contains?(text, "\n"))}
            end

          {:error, _reason} ->
            :error
        end

      _other ->
        :error
    end
  end

  # A JSON value with its secrets taken out, and whether anything was.
  defp walk(%Jason.OrderedObject{values: pairs} = object) do
    {pairs, changed?} =
      Enum.map_reduce(pairs, false, fn {key, value}, changed? ->
        {new_key, key_changed?} = walk(key)

        {new_value, value_changed?} =
          if secret_name?(key), do: secret(key, value), else: walk(value)

        {{new_key, new_value}, changed? or key_changed? or value_changed?}
      end)

    {%{object | values: pairs}, changed?}
  end

  defp walk(list) when is_list(list), do: walk_all(list, &walk/1)

  defp walk(text) when is_binary(text) do
    redacted = redact(text)
    {redacted, redacted != text}
  end

  defp walk(other), do: {other, false}

  defp walk_all(list, fun) do
    Enum.map_reduce(list, false, fn value, changed? ->
      {value, now?} = fun.(value)
      {value, changed? or now?}
    end)
  end

  # The value under a name that marks a secret. A reference to one
  # (`$NAME`), an empty value and a flag stay; whatever a list or an
  # object under the name holds is taken as secret too; an Authorization
  # header keeps its scheme.
  defp secret(_key, "$" <> _ = reference), do: {reference, false}
  defp secret(_key, value) when value in ["", @marker, nil, true, false], do: {value, false}

  defp secret(key, value) when is_binary(value) do
    redacted =
      if authorization?(key) do
        case credentials(value, 0, byte_size(value)) do
          nil -> value
          {from, _to, marker} -> binary_part(value, 0, from) <> marker
        end
      else
        @marker
      end

    {redacted, redacted != value}
  end

  defp secret(_key, value) when is_number(value), do: {@marker, true}
  defp secret(key, list) when is_list(list), do: walk_all(list, &secret(key, &1))

  defp secret(key, %Jason.OrderedObject{values: pairs} = object) do
    {pairs, changed?} =
      walk_all(pairs, fn {name, value} ->
        {value, changed?} = secret(key, value)
        {{name, value}, changed?}
      end)

    {%{object | values: pairs}, changed?}
  end

  defp secret_name?(key) do
    Regex.match?(~r/(?:token|secret|password|passwd|api[_-]?key|authorization)$/i, key) or
      Regex.match?(~r/^[A-Z0-9_]*KEY$/, key)
  end

  defp authorization?(key), do: Regex.match?(~r/authorization$/i, key)

  ## Text

  defp text_rules(text) do
    text
    # Private keys in PEM form.
    |> replace(
      ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----/s,
      "[private key redacted]"
    )
    |> named_values()
    # A scheme and a credential with no header name in front.
    |> replace(
      ~r/(?:\b|(?<=\\[nrt]))(bearer\s+)(?!\$)[A-Za-z0-9._~+\/=-]{16,}/i,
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

  # A name that marks a secret, then `=` or `:`: an Authorization header,
  # a name that ends in token, secret, password or an API key in any case,
  # or a name in capitals that ends in KEY, as environment variables do.
  # The name may close a quote of its own, as a JSON key does, and may
  # follow JSON's escaped newline or tab.
  defp names do
    ~r/(?:\b|(?<=\\[nrt]))(?:((?i)authorization)|((?i)[A-Za-z0-9_.-]*(?:token|secret|password|passwd|api[_-]?key))|([A-Z0-9_]*KEY))(\\*(?:["']|u0022|u0027))?[ \t]*[=:][ \t]*/
  end

  # Replaces the value after each name, left to right. A name found inside
  # a value already taken out is passed over.
  defp named_values(text) do
    {out, cursor} =
      names()
      |> Regex.scan(text, return: :index)
      |> Enum.reduce({[], 0}, fn [{start, length}, auth | rest], {out, cursor} ->
        close = Enum.at(rest, 2, {-1, 0})

        found =
          if start >= cursor do
            if elem(auth, 0) >= 0,
              do: authorization(text, start, start + length, elem(close, 0) >= 0),
              else: value(text, start + length)
          end

        case found do
          nil -> {out, cursor}
          {from, to, marker} -> {[out, binary_part(text, cursor, from - cursor), marker], to}
        end
      end)

    IO.iodata_to_binary([out, binary_part(text, cursor, byte_size(text) - cursor)])
  end

  # The value that begins at `at`, as `{from, to, marker}`, quotes and
  # all, or `nil` when there is nothing to take out: no value, a reference
  # (`$NAME`) or a value already taken out.
  defp value(text, at) do
    case opening(text, at) do
      :none ->
        to = unquoted_end(text, at)
        if to > at and not kept?(text, at), do: {at, to, @marker}

      {_kind, inner} = opener ->
        {content_end, to} = closing(text, opener)
        if content_end > inner and not kept?(text, inner), do: {at, to, @marker}
    end
  end

  defp kept?(text, at), do: starts?(text, at, "$") or starts?(text, at, @marker)

  defp starts?(text, at, prefix) do
    size = byte_size(prefix)
    at + size <= byte_size(text) and binary_part(text, at, size) == prefix
  end

  # The credentials of an Authorization header whose name runs from
  # `start` and whose value begins at `at`. In a quoted value
  # (`"Authorization": "..."`), or inside a quoted string that opens just
  # before the name (`-H "Authorization: ..."`), they are everything up to
  # the closing quote, the scheme apart. Otherwise they are read as a
  # header gives them. `key?` says the name closed a quote of its own, so
  # a quote before it opened the name and not the header.
  defp authorization(text, start, at, key?) do
    enclosing = if key?, do: nil, else: opener_before(text, start)

    case opening(text, at) do
      {_kind, inner} = opener ->
        credentials(text, inner, elem(closing(text, opener), 0))

      :none when enclosing != nil ->
        {content_end, _to} = closing(text, put_elem(enclosing, 1, at))
        credentials(text, at, content_end)

      :none ->
        header(text, at)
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
      word == "" or kept?(text, at) ->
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
  # value, each quoted or not, with commas between them.
  defp parameters_end(text, at) do
    equals = text |> blanks_end(parameter_name_end(text, at))
    value_end = token_end(text, blanks_end(text, equals + 1), [?\s, ?\t, ?\n, ?\r, ?", ?', ?,])
    comma = blanks_end(text, value_end)

    with ?, <- byte(text, comma),
         next = blanks_end(text, comma + 1),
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
  # its closing quote. An unclosed one runs to the end of its line.
  #
  # Each time text goes into a JSON string, a quote gains a backslash and
  # each backslash becomes two. A quote opened behind `k` backslashes is
  # closed by a quote behind `m` of them where `m` leaves `k` over when
  # divided by `2 * (k + 1)`: one more level of escaping leaves `k + 2`
  # over (an escaped quote inside the value), and a backslash that is part
  # of the value adds `2 * (k + 1)`.
  defp closing(text, {{:double, k}, inner}) do
    find_close(text, inner, ["\"", "\n"], fn at ->
      if rem(backslashes_before(text, at), 2 * (k + 1)) == k, do: {at - k, at + 1}
    end)
  end

  defp closing(text, {{:unicode, k}, inner}) do
    find_close(text, inner, ["u0022", "\n"], fn at ->
      m = backslashes_before(text, at)
      if m > 0 and rem(m, 2 * k) == rem(k, 2 * k), do: {at - k, at + 5}
    end)
  end

  # In single quotes nothing is escaped, and the closing quote is one
  # that ends a word, so that `'don't'` is one value.
  defp closing(text, {:single, inner}) do
    find_close(text, inner, ["'", "\n"], fn at ->
      unless word_byte?(byte(text, at + 1)), do: {at, at + 1}
    end)
  end

  defp find_close(text, from, patterns, closes) do
    size = byte_size(text)

    case :binary.match(text, patterns, scope: {from, size - from}) do
      :nomatch ->
        {size, size}

      {at, _length} ->
        if byte(text, at) == ?\n do
          {at, at}
        else
          closes.(at) || find_close(text, at + 1, patterns, closes)
        end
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
