defmodule Joseph.Secrets.Json do
  @moduledoc """
  Masking a text that is one whole JSON document, an object or an array,
  as a task's report is. It is decoded with Jason, keeping the order of
  members, and walked:

    * the value of a member whose name is a secret's name
      (`Joseph.Secrets.Scanner.secret_name?/1`) is replaced whole,
      whatever it holds, unless it is an empty string, `null`, `true`,
      `false`, `[]`, `{}` or already a marker; an Authorization header's
      keeps the scheme it begins with, if it is one the rules know;
    * the value of a member whose name is a short name of a password
      (`pw`, `pass`, `DB_PASS`) is replaced when it is a string that
      looks like a secret, and not a number, a path or a sentence
      (`{"pass": 2314}`, `{"pwd": "/home/garth"}` stay);
    * in an object whose `name`, `key`, `variable` or `label` is a
      secret's name, so is the member `value`, `val` or `content`
      (`{"name": "DB_PASSWORD", "value": "..."}`); when it is a short
      name of a password, the value that looks like a secret
      (`{"name": "DB_PASS", "value": "..."}`); when it is a header's,
      a cookie's or a session's, the value as under that name
      (`{"name": "Cookie", "value": "..."}`, as a HAR file has it). A
      `label` and a `content` are often a person's words, so with either
      of them the value must look like a secret
      (`{"label": "Token", "value": "12.4k left"}` stays), unless the name
      is a variable's of two parts or more (`DB_PASSWORD`);
    * in an array of two strings, the second is the value the first
      names, as in such an object (`[["DB_PASSWORD", "..."]]`): any value
      after such a variable's name, and after another name one that looks
      like a secret (`["PASS", "FAIL"]` and `["Authorization",
      "Content-Type"]` stay);
    * a string under a session's name (`{"session": "..."}`,
      `Joseph.Secrets.Scanner.string_secret_name?/1`) is replaced when it
      looks like a token, and not a UUID or a word, and under
      `login_code` when it is written as a login code too;
    * under a cookie's name (`cookie`, `cookies`, `set-cookie`) a string
      that holds `=` or looks like a token is replaced, and in objects
      there each `value` and every other string but a cookie's
      attributes (`{"cookies": [{"name": "sid", "value": "..."}]}`);
    * in an array, the string after a long option that takes a secret is
      replaced (`["--token", "..."]`), as an argument list, and the one
      after a short option (`--pass`, `-p`) when it looks like a secret;
    * every other string, member names included, is masked as a text of
      its own, which decodes a string that is itself a JSON document, up
      to the scanner's limit of levels.

  The document is encoded again only if something changed, pretty if it
  was printed pretty; otherwise the text is kept as it was, byte for byte.
  Nothing here parses JSON by hand: a text Jason cannot decode is not a
  document, and the scanner reads it as text.
  """

  alias Joseph.Secrets.{RuleSet, Scanner}
  alias Jason.OrderedObject

  @marker "[redacted]"

  # The members of a record that hold its name, and those that hold its
  # value (`{"name": "DB_PASS", "value": "..."}`).
  @record_names ~w(name key variable label)
  @value_names ~w(value val content)

  # A cookie's attributes in a cookie jar, which hold no secret.
  @cookie_attributes ~w(name domain path expires expiry expirationdate httponly secure samesite
                        size session hostonly priority sourcescheme sourceport partitionkey
                        storeid max-age maxage comment version)

  @doc "Whether `text` could be a JSON object or array: its first character that is not white space opens one."
  def document?(text) when is_binary(text) do
    case String.trim_leading(text) do
      "{" <> _ -> true
      "[" <> _ -> true
      _ -> false
    end
  end

  @doc """
  `{:ok, masked}` when `text` is a whole JSON document, with its strings
  masked at `level` (see `Joseph.Secrets.Scanner.scan/2`), or `:error`
  when it is not one.
  """
  def mask(text, level) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, value} when is_list(value) or is_struct(value, OrderedObject) ->
        if byte_size(text) >= Scanner.parallel_from(), do: prepare(value, level)

        case walk(value, level) do
          {_value, false} -> {:ok, text}
          {masked, true} -> {:ok, Jason.encode!(masked, pretty: pretty?(text))}
        end

      _ ->
        :error
    end
  end

  # Whether the document was printed with each member on a line of its
  # own: a newline and an indent straight after its first bracket. Only
  # then is it printed that way again, so that a compact document, deep
  # or not, does not grow by the indentation.
  defp pretty?(text), do: Regex.match?(~r/\A\s*[\[{][ \t]*\r?\n[ \t]+\S/, text)

  defp walk(%OrderedObject{values: members}, level) do
    paired = paired(members)

    {members, changed?} =
      Enum.map_reduce(members, false, fn {name, value}, changed? ->
        masked_name = cached({:scan, name, level}, fn -> Scanner.scan(name, level) end)
        kind = cached({:kind, name}, fn -> kind(name) end)
        # A record's `value` is what its `name` or `key` names.
        kind = if kind == :value, do: record_kind(paired, name, value), else: kind

        {value, value_changed?} = value(kind, value, level)
        {{masked_name, value}, changed? or value_changed? or masked_name != name}
      end)

    {%OrderedObject{values: members}, changed?}
  end

  # A pair of strings, a name and its value, is a record when the name
  # is a header's or a cookie's, or a variable's in capitals
  # (`["DB_PASS", "..."]`), so that a pair of words (`["token",
  # "refresh"]`) stays.
  defp walk([name, value] = list, level) when is_binary(name) and is_binary(value) do
    kind = cached({:pair, name}, fn -> pair_kind(name) end)

    case kind != nil and labelled?(kind, name, value) do
      false ->
        items(list, level)

      true ->
        {masked_name, name_changed?} = walk(name, level)
        {value, value_changed?} = value(kind, value, level)
        {[masked_name, value], name_changed? or value_changed?}
    end
  end

  defp walk(list, level) when is_list(list), do: items(list, level)

  defp walk(text, level) when is_binary(text) do
    masked = cached({:scan, text, level}, fn -> Scanner.scan(text, level) end)
    {masked, masked != text}
  end

  defp walk(other, _level), do: {other, false}

  # An item after a long option that takes a secret (`--token`) is its
  # value, and so is one after a short option (`--pass`, `-p`) that looks
  # like a secret; after `-p`, which also names a port or a project, it
  # must have a letter and a digit too.
  defp items(list, level) do
    {items, {changed?, _option}} =
      Enum.map_reduce(list, {false, nil}, fn item, {changed?, option} ->
        {masked, item_changed?} =
          if is_binary(item) and not kept?(item) and option_value?(option, item),
            do: {@marker, true},
            else: walk(item, level)

        {masked, {changed? or item_changed?, cached({:option, item}, fn -> option(item) end)}}
      end)

    {items, changed?}
  end

  # A value, by what its name says of it.
  defp value(kind, value, level) do
    cond do
      kept?(value) -> {value, false}
      kind == :header -> {header(value), true}
      kind == :secret -> {@marker, true}
      kind == :short and Scanner.secret_value?(value) -> {@marker, true}
      kind == :cookie -> cookies(value, level)
      kind == :session and Scanner.token_value?(value) -> {@marker, true}
      kind == :login_code and login_code?(value) -> {@marker, true}
      true -> walk(value, level)
    end
  end

  # A login code is masked whatever its two groups hold, all letters too.
  defp login_code?(value) do
    is_binary(value) and
      (Scanner.token_value?(value) or value =~ ~r/\A[0-9A-Z]{4}-[0-9A-Z]{4}\z/i)
  end

  # What a member's name says of its value.
  defp kind(name) do
    cond do
      Scanner.header_name?(name) -> :header
      Scanner.secret_name?(name) -> :secret
      Scanner.short_name?(name) -> :short
      Scanner.cookie_name?(name) -> :cookie
      name =~ ~r/\A\s*login[_-]?code\s*\z/i -> :login_code
      Scanner.string_secret_name?(name) -> :session
      String.downcase(name) in @value_names -> :value
      true -> nil
    end
  end

  # A document repeats its names, in an array of objects most of all, so
  # what is worked out from a name is kept for the rest of the scan, in
  # the dictionary of the process the scan runs in.
  defp cached(key, fun) do
    key = {__MODULE__, key}

    # Nil is an answer too: most names say nothing of their value.
    case Process.get(key, :none) do
      :none ->
        value = fun.()
        Process.put(key, value)
        value

      value ->
        value
    end
  end

  # How many of a large document's strings a process scans at a time.
  @batch 500

  # Scans the strings of a large document a few batches at a time and
  # keeps the results for the walk, which reads them one by one. A string
  # that could not be scanned is left to the walk, where it withholds the
  # text unless its name has it replaced whole. A long string is left to
  # it as well, since its rules run side by side.
  defp prepare(value, level) do
    {names, texts} = strings(value, {%{}, %{}})

    jobs =
      for({name, _} <- names, do: {:kind, name}) ++
        for {text, _} <- Map.merge(names, texts), do: {:scan, text, level}

    jobs
    |> Enum.reject(fn job ->
      byte_size(elem(job, 1)) >= Scanner.parallel_from() or
        Process.get({__MODULE__, job}, :none) != :none
    end)
    |> Enum.chunk_every(@batch)
    |> Scanner.side_by_side(fn batch -> Enum.flat_map(batch, &prepared/1) end)
    |> Enum.each(fn batch ->
      Enum.each(batch, fn {job, result} -> Process.put({__MODULE__, job}, result) end)
    end)
  end

  defp prepared({:kind, name} = job), do: [{job, kind(name)}]

  defp prepared({:scan, text, level} = job) do
    case Scanner.try_scan(text, level) do
      {:ok, masked} -> [{job, masked}]
      :error -> []
    end
  end

  # The distinct names and strings of a document.
  defp strings(%OrderedObject{values: members}, found) do
    Enum.reduce(members, found, fn {name, value}, {names, texts} ->
      strings(value, {Map.put(names, name, true), texts})
    end)
  end

  defp strings(list, found) when is_list(list), do: Enum.reduce(list, found, &strings/2)
  defp strings(text, {names, texts}) when is_binary(text), do: {names, Map.put(texts, text, true)}
  defp strings(_other, found), do: found

  defp option(item) when is_binary(item) do
    cond do
      Scanner.secret_option?(item) -> :long
      item == "-p" -> :p
      Scanner.short_option?(item) -> :short
      true -> nil
    end
  end

  defp option(_item), do: nil

  defp option_value?(:long, _item), do: true
  defp option_value?(:short, item), do: Scanner.secret_value?(item)

  defp option_value?(:p, item),
    do: Scanner.secret_value?(item) and item =~ ~r/[A-Za-z]/ and item =~ ~r/[0-9]/

  defp option_value?(nil, _item), do: false

  # What a cookie's name holds: a string that holds `=` (a header) or
  # looks like a token goes whole; in a jar, every string but the
  # attributes.
  defp cookies(value, level) when is_binary(value) do
    if cookie?(value), do: {@marker, true}, else: walk(value, level)
  end

  defp cookies(list, level) when is_list(list) do
    {items, changed} = Enum.map(list, &cookies(&1, level)) |> Enum.unzip()
    {items, Enum.any?(changed)}
  end

  defp cookies(%OrderedObject{values: members}, level) do
    {members, changed} =
      members
      |> Enum.map(fn {name, value} ->
        masked_name = cached({:scan, name, level}, fn -> Scanner.scan(name, level) end)

        {value, changed?} =
          cond do
            kept?(value) -> {value, false}
            String.downcase(name) in @cookie_attributes -> walk(value, level)
            is_binary(value) -> {@marker, true}
            true -> cookies(value, level)
          end

        {{masked_name, value}, changed? or masked_name != name}
      end)
      |> Enum.unzip()

    {%OrderedObject{values: members}, Enum.any?(changed)}
  end

  defp cookies(other, level), do: walk(other, level)

  defp cookie?(value), do: String.contains?(value, "=") or Scanner.token_value?(value)

  # An Authorization header's value keeps a scheme it names, and loses
  # the rest.
  defp header(value) when is_binary(value) do
    case Scanner.scheme(value) do
      nil -> @marker
      scheme -> scheme <> " " <> @marker
    end
  end

  defp header(_value), do: @marker

  @doc "Whether an object's member `key` may hold a record's value."
  def value_member?(key), do: String.downcase(key) in @value_names

  @doc "Whether an object's member `key` may hold a record's name."
  def name_member?(key), do: String.downcase(key) in @record_names

  @doc "Whether `name`, in the member `key`, names something whose value may be a secret."
  def secret_record?(key, name),
    do: record_name?(String.downcase(key), name) and cached_kind(name) != nil

  @doc """
  Whether a name/value record found in a text that is no document holds a
  secret, as it would in one: `name_key` is the member that holds the
  `name` and `value_key` the one that holds the `value`, or both are nil
  for a pair of strings.
  """
  def record?(nil, name, nil, value) do
    kind = pair_kind(name)
    kind != nil and labelled?(kind, name, value) and secret?(kind, value)
  end

  def record?(name_key, name, value_key, value) do
    member = String.downcase(name_key)

    with true <- record_name?(member, name),
         kind when kind != nil <- cached_kind(name),
         kind when kind != nil <- record_kind([{kind, member, name}], value_key, value) do
      secret?(kind, value)
    else
      _ -> false
    end
  end

  # Whether a string is a secret, by what its name says of it.
  defp secret?(kind, value) do
    case kind do
      :short -> Scanner.secret_value?(value)
      :cookie -> cookie?(value)
      :session -> Scanner.token_value?(value)
      :login_code -> login_code?(value)
      _header_or_secret -> true
    end
  end

  # What an object's `name`, `key`, `variable` and `label` members name,
  # as `{kind, member, name}`: a secret (`:secret`), a header (`:header`),
  # a password by a short name (`:short`), a cookie (`:cookie`), a session
  # (`:session`) or a login code (`:login_code`), the one that masks the
  # most first.
  @kinds [:secret, :header, :short, :cookie, :session, :login_code]

  defp paired(members) do
    names =
      for {member, name} <- members,
          is_binary(name),
          member = String.downcase(member),
          record_name?(member, name),
          kind = cached_kind(name),
          do: {kind, member, name}

    Enum.sort_by(names, fn {kind, _, _} -> Enum.find_index(@kinds, &(&1 == kind)) end)
  end

  # What the names of a record say of the value of its `value_key`, or
  # nil. Under a `label`, or a `content`, the value must look like a
  # secret too, but beside a variable's name
  # (`Joseph.Secrets.Scanner.labelled_value?/2`), and it is not a person's
  # words about it (`described?/2`).
  defp record_kind(names, value_key, value) do
    Enum.find_value(names, fn {kind, member, name} ->
      if (member != "label" and String.downcase(value_key) != "content") or
           (labelled?(kind, name, value) and not described?(name, value)),
         do: kind
    end)
  end

  # Whether a label's or a content's value is what a person wrote about
  # the secret, not the secret: one capitalised word that tells its state,
  # as a page shows it (`Expired`, `Revoked`,
  # `Joseph.Secrets.Rules.state_word/0`), or words that name it again and
  # do not say what it is (`The key for the API` beside `api_key`, `The
  # database password` beside `DB_PASSWORD`). Any other word may be a
  # password (`HUNTER`, `required`, `Summer`), and so may words that do
  # not name it (`correct horse battery staple`) or say what it is (`my
  # password is hunter`). Only letters count, so a word with a digit or a
  # sign is a secret's (`the password x7#q`).
  defp described?(_name, value) when not is_binary(value), do: false

  defp described?(name, value) do
    # A value found in escaped JSON may end with the escape of its break.
    value = value |> String.trim_trailing("\\") |> String.trim()

    :re.run(value, RuleSet.get().state_word, [{:capture, :none}]) == :match or
      names_again?(name, value)
  end

  # The words with which a text says what a secret is.
  @saying ~w(is was are were be equals reads becomes set)

  # Words of letters, two or more, one of them a part of three letters or
  # more of the name (`key` and `api` in `api_key`).
  defp names_again?(name, value) do
    words = value |> String.trim_trailing(".") |> String.split([" ", "\t"], trim: true)

    with [_, _ | _] <- words,
         true <- Enum.all?(words, &letters?/1),
         false <- Enum.any?(words, &(String.downcase(&1) in @saying)) do
      parts =
        name
        |> String.downcase()
        |> String.split(["_", "-", "."], trim: true)
        |> Enum.filter(&(byte_size(&1) >= 3))

      Enum.any?(words, &(String.downcase(&1) in parts))
    else
      _ -> false
    end
  end

  defp letters?(<<>>), do: true
  defp letters?(<<c, rest::binary>>) when c in ?a..?z or c in ?A..?Z, do: letters?(rest)
  defp letters?(_), do: false

  defp labelled?(kind, _name, value) when kind in [:header, :cookie],
    do: is_binary(value) and not Scanner.header_value?(value)

  defp labelled?(_kind, name, value), do: Scanner.labelled_value?(name, value)

  # A label is often a person's words ("API key"), so only one with no
  # space names a variable.
  defp record_name?(member, value) when member in ["label", "variable"],
    do: not String.match?(value, ~r/\s/)

  defp record_name?(member, _value), do: member in @record_names

  # A text repeats the names of its records as a document does.
  defp cached_kind(name), do: cached({:paired, name}, fn -> paired_kind(name) end)

  defp paired_kind(name) do
    case kind(name) do
      :value -> nil
      kind -> kind
    end
  end

  defp pair_kind(name) do
    case paired_kind(name) do
      kind when kind in [:header, :cookie] -> kind
      kind when kind != nil -> if name =~ ~r/\A[A-Z][A-Z0-9_]*\z/, do: kind
      nil -> nil
    end
  end

  defp kept?(value) when value in ["", nil, true, false, [], @marker], do: true
  defp kept?(%OrderedObject{values: []}), do: true
  defp kept?(value) when is_binary(value), do: left_out?(value)
  defp kept?(_value), do: false

  # Dots or an ellipsis for a value left out (`...`, `…`).
  defp left_out?(<<".", ".", rest::binary>>), do: dots?(rest)
  defp left_out?(<<"\u2026", rest::binary>>), do: ellipses?(rest)
  defp left_out?(_value), do: false

  defp dots?(<<>>), do: true
  defp dots?(<<".", rest::binary>>), do: dots?(rest)
  defp dots?(_), do: false

  defp ellipses?(<<>>), do: true
  defp ellipses?(<<"\u2026", rest::binary>>), do: ellipses?(rest)
  defp ellipses?(_), do: false
end
