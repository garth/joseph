defmodule Joseph.Secrets.RuleSet do
  @moduledoc """
  The rules `Joseph.Secrets` runs, compiled once and kept in
  `:persistent_term`: the gitleaks rules from `priv/secrets/gitleaks.json`
  (see `dev/secrets/update.sh`) and Joseph's own (`Joseph.Secrets.Rules`).

  Gitleaks rules are taken as gitleaks v8.30.1's detector applies them,
  with these differences:

    * A rule scoped to file paths is left out, since a text has no path.
      So is an allowlist that needs a path or a commit to match.
    * 101 patterns begin with `[\\w.-]{0,50}?` (five of them twice), a lazy
      prefix that only widens the match to take in the name before the
      keyword. Go's RE2 runs it in linear time, but PCRE tries it again at
      every start position, up to 50 times (2,500 for the doubled ones).
      It is removed. The rest of each pattern does not depend on it, so
      the capture groups, and so the secret, are the same; only the match
      starts later. An allowlist that is matched against the whole match
      gets the name back: up to 50 characters of `[\\w.-]` before it, for
      each prefix removed.
    * 150 patterns end the token with `(?:[\\x60'"\\s;]|\\\\[nr]|$)`: a
      backtick, a quote, white space, a semicolon or the end must follow
      it. That holds in source code, which gitleaks is written for, but
      not in a message, where a token is followed by a full stop, a
      comma, a bracket, Markdown's `**`, a colon or the rest of an
      address. The ending is replaced by `(?![A-Za-z0-9_-])`: no letter,
      digit, `_` or `-` may follow, so a token still cannot be the start
      of a longer one. The generic rule (`generic-api-key`) is widened
      less, since its value takes `.` and `=` and would then reach into
      code (`key = config.get(...)`): it also takes a value followed by a
      comma or a closing bracket, angle bracket or `*`, and one opened by
      `<`, `[`, `(` or `*` (`app_key: <x>`, `**x**`), but not one followed
      by `(`.

  Every rule's keywords are casefolded, and one pass of all of them over
  the casefolded text (`:binary.matches/2`, Aho-Corasick) says which rules
  can match. That pass reports matches that do not overlap, so a keyword
  inside another that was reported is counted as found too, and the few
  keywords that can begin inside another one and run past its end are
  looked for one by one.
  """

  @key {__MODULE__, :set}

  # The source of every module that decides what is masked: the rules,
  # how they are loaded and applied, the JSON walk and the bounds. Their
  # hash is part of the version, so any change to them, a pattern, a
  # limit such as the match limit or the levels of JSON, or the logic,
  # makes every masked copy stale and the history is masked again.
  @sources Enum.map(
             ~w(rules.ex rule_set.ex rule.ex scanner.ex json.ex yaml.ex members.ex ../secrets.ex),
             &Path.expand(&1, __DIR__)
           )
  for source <- @sources, do: @external_resource(source)
  @source_hash :crypto.hash(:sha256, Enum.map(@sources, &File.read!/1))

  # The ending of 150 gitleaks patterns, and what it is replaced by (see
  # the moduledoc).
  @terminator "(?:[\\x60'\"\\s;]|\\\\[nr]|$)"
  @token_end "(?![A-Za-z0-9_-])"

  # The generic rule's ending and what may come before its value, and
  # what they are replaced by.
  @generic "generic-api-key"
  @generic_end "(?:[\\x60'\"\\s;,)\\]>*]|\\\\[nr]|$)"
  @generic_open "[\\x60'\"\\s=]{0,5}"
  @generic_open_wide "[\\x60'\"\\s=<\\[(*]{0,5}"

  alias Joseph.Secrets.Rule

  @doc "The compiled rule set, loading it on first use."
  def get do
    case :persistent_term.get(@key, nil) do
      nil ->
        set = load()
        :persistent_term.put(@key, set)
        set

      set ->
        set
    end
  end

  @doc "The source files whose hash is part of the version."
  def sources, do: @sources

  @doc "The rule set's version: a hash of the rules and of how they are applied."
  def version, do: get().version

  @doc "Drops the compiled set, so the next `get/0` loads it again (for tests)."
  def reset, do: :persistent_term.erase(@key)

  @doc "The path of the gitleaks rules in JSON."
  def gitleaks_path, do: Application.app_dir(:joseph, "priv/secrets/gitleaks.json")

  defp load do
    raw = File.read!(gitleaks_path())
    config = Jason.decode!(raw)
    definitions = Joseph.Secrets.Rules.definitions()

    rules =
      Enum.flat_map(config["rules"], &gitleaks_rule/1) ++ Enum.map(definitions, &joseph_rule/1)

    keywords = rules |> Enum.flat_map(& &1.keywords) |> Enum.uniq()
    indexed = Enum.with_index(rules)

    %{
      rules: List.to_tuple(rules),
      always: for({%{keywords: []}, i} <- indexed, do: i),
      by_keyword:
        Enum.reduce(indexed, %{}, fn {rule, i}, acc ->
          Enum.reduce(rule.keywords, acc, &Map.update(&2, &1, [i], fn list -> [i | list] end))
        end),
      keywords: :binary.compile_pattern(keywords),
      contained: contained(keywords),
      prone: prone(keywords),
      global: config |> Map.get("allowlist", %{}) |> allowlist() |> List.wrap(),
      name: compile!(Joseph.Secrets.Rules.name_pattern()),
      header: compile!(Joseph.Secrets.Rules.header_pattern()),
      scheme: compile!(Joseph.Secrets.Rules.scheme_pattern()),
      names_own: compile!(Joseph.Secrets.Rules.names_own()),
      empty_values: compile!(Joseph.Secrets.Rules.empty_values()),
      short_name: compile!(Joseph.Secrets.Rules.short_name_pattern()),
      plain_value: compile!(Joseph.Secrets.Rules.plain_value()),
      string_name: compile!(Joseph.Secrets.Rules.string_name_pattern()),
      cookie_name: compile!(Joseph.Secrets.Rules.cookie_name_pattern()),
      token_value: compile!(Joseph.Secrets.Rules.token_value()),
      label_value: compile!(Joseph.Secrets.Rules.label_value()),
      weak_name: compile!(Joseph.Secrets.Rules.weak_name()),
      variable_name: compile!(Joseph.Secrets.Rules.variable_name()),
      record_values:
        Map.new([:json, :yaml], fn form ->
          {form, named(bytes!(Joseph.Secrets.Rules.record_value(form)))}
        end),
      record_name: named(bytes!(Joseph.Secrets.Rules.record_name())),
      code_line: compile!(Joseph.Secrets.Rules.code_line()),
      article: compile!(Joseph.Secrets.Rules.article_pattern()),
      word_value: compile!(Joseph.Secrets.Rules.word_value()),
      state_word: compile!(Joseph.Secrets.Rules.state_word()),
      header_value: compile!(Joseph.Secrets.Rules.header_value()),
      option: compile!(Joseph.Secrets.Rules.option_pattern()),
      short_option: compile!(Joseph.Secrets.Rules.short_option_pattern()),
      yaml: Joseph.Secrets.Yaml.patterns(),
      members: Joseph.Secrets.Members.patterns(),
      scanner: Joseph.Secrets.Scanner.patterns(),
      version: version(fingerprint(raw, definitions))
    }
  end

  @doc """
  What the version is a hash of: the gitleaks rules as read, Joseph's
  rule definitions, the source of the modules that apply them
  (`rules.ex`, `rule_set.ex`, `rule.ex`, `scanner.ex`, `json.ex`,
  `yaml.ex`, `members.ex` and `secrets.ex`, so their patterns, limits and logic), and the versions of
  what they run on: PCRE, the Unicode tables and Jason.
  """
  def fingerprint(raw, definitions) do
    %{
      gitleaks: raw,
      definitions: definitions,
      sources: @source_hash,
      pcre: :re.version(),
      unicode: String.Unicode.version(),
      jason: to_string(Application.spec(:jason, :vsn))
    }
  end

  @doc "The version for a `fingerprint/2`: 16 hex characters of its hash."
  def version(%{} = fingerprint) do
    fingerprint
    |> Enum.sort()
    |> :erlang.term_to_binary([:deterministic, minor_version: 2])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @prefix "[\\w.-]{0,50}?"

  defp gitleaks_rule(%{"regex" => source} = rule) when is_binary(source) do
    if Map.has_key?(rule, "path") do
      []
    else
      prefixes = length(String.split(source, @prefix)) - 1

      [
        %Rule{
          id: rule["id"],
          source: :gitleaks,
          regex: compile!(source |> String.replace(@prefix, "") |> token_end(rule["id"])),
          secret_group: rule["secretGroup"],
          entropy: rule["entropy"],
          prefix: 50 * prefixes,
          keywords: rule |> Map.get("keywords", []) |> Enum.map(&fold/1) |> Enum.uniq(),
          allowlists:
            rule |> Map.get("allowlists", []) |> Enum.flat_map(&List.wrap(allowlist(&1)))
        }
      ]
    end
  end

  defp gitleaks_rule(_path_only), do: []

  defp token_end(source, @generic) do
    source
    |> String.replace(@terminator, @generic_end)
    |> String.replace(@generic_open, @generic_open_wide)
  end

  defp token_end(source, _id), do: String.replace(source, @terminator, @token_end)

  defp joseph_rule(definition) do
    {regex, names} = named(compile!(definition.regex))

    %Rule{
      id: definition.id,
      source: :joseph,
      regex: regex,
      names: names,
      secret: definition.secret,
      extend: definition[:extend],
      require: definition[:require] && compile_each(definition.require),
      reject: definition[:reject] && compile!(definition.reject),
      near: definition[:near] && compile_near(definition.near),
      record: definition[:record],
      prose: definition[:prose] && compile!(definition.prose),
      query: definition[:query],
      allow: definition[:allow],
      gate: definition[:gate] && compile!(definition.gate),
      keywords: Enum.map(definition.keywords, &fold/1),
      marker: definition[:marker] || :plain
    }
  end

  # A pattern that is run at many places of one text. It reads bytes: each
  # run of a Unicode pattern checks the whole text first.
  defp bytes!(source) do
    {:ok, regex} = :re.compile(source)
    regex
  end

  # A pattern with the names of its groups.
  defp named(regex) do
    {:namelist, names} = :re.inspect(regex, :namelist)
    {regex, names}
  end

  # An allowlist as gitleaks applies it to a finding, or nil when it can
  # never apply to a text: one that needs a path or a commit to match
  # (condition AND), or that has only paths and commits.
  defp allowlist(%{} = list) do
    regexes = list |> Map.get("regexes", []) |> Enum.map(&compile!/1)
    stopwords = list |> Map.get("stopwords", []) |> Enum.map(&String.downcase/1)
    needs_more? = list["paths"] not in [nil, []] or list["commits"] not in [nil, []]
    condition = if list["condition"] == "AND", do: :and, else: :or

    cond do
      regexes == [] and stopwords == [] ->
        nil

      condition == :and and needs_more? ->
        nil

      true ->
        %{
          target: target(list["regexTarget"]),
          regexes: regexes,
          stopwords: stopwords,
          condition: condition
        }
    end
  end

  defp target("match"), do: :match
  defp target("line"), do: :line
  defp target(_secret), do: :secret

  defp compile_each(%{} = by_group), do: Map.new(by_group, fn {k, v} -> {k, compile!(v)} end)
  defp compile_each(source), do: compile!(source)

  defp compile_near(near) do
    Map.new(near, fn {group, pairs} ->
      {group,
       for(
         {value, around} <- pairs,
         do: {compile!(value), around |> List.wrap() |> Enum.map(&compile!/1)}
       )}
    end)
  end

  defp compile!(source) do
    case :re.compile(source, [:unicode]) do
      {:ok, regex} ->
        regex

      {:error, reason} ->
        raise ArgumentError, "bad pattern #{inspect(source)}: #{inspect(reason)}"
    end
  end

  # The two characters outside ASCII that a pattern takes for an ASCII
  # letter when it ignores case: the long s and the Kelvin sign.
  @folds %{"\u017F" => "s", "\u212A" => "k"}

  @doc """
  `text` with its ASCII letters in lower case, as keywords, which are all
  ASCII, are matched. What else a pattern that ignores case reads as an
  ASCII letter is written as that letter; other characters stay, as
  folding all of Unicode took a sixth of a second for 1 MB of source.
  """
  def fold(text) do
    text
    |> String.downcase(:ascii)
    |> String.replace(Map.keys(@folds), &Map.fetch!(@folds, &1))
  end

  # For each keyword, the other keywords inside it, which are in the text
  # whenever it is.
  defp contained(keywords) do
    for k <- keywords, into: %{} do
      {k, for(o <- keywords, o != k, String.contains?(k, o), do: o)}
    end
  end

  # For each keyword, those that can begin inside it and run past its end,
  # which a pass that reports no overlapping matches can miss once it has
  # found the first.
  defp prone(keywords) do
    for a <- keywords, into: %{} do
      {a, for(b <- keywords, a != b, overlaps?(a, b), do: b)}
    end
  end

  # Whether a proper end of `a` is a proper beginning of `b`.
  defp overlaps?(a, b) do
    longest = min(byte_size(a), byte_size(b)) - 1

    Enum.any?(1..longest//1, fn n ->
      binary_part(a, byte_size(a) - n, n) == binary_part(b, 0, n)
    end)
  end
end
