defmodule Joseph.Secrets.Rules do
  @moduledoc """
  Joseph's own rules, which `Joseph.Secrets` runs beside the gitleaks
  rules. Gitleaks is tuned to find secrets in code with few false alarms:
  its generic rule wants a value of ten characters or more with some
  entropy, and it has no rule for an Authorization header or a password
  in an address. These rules catch what a person types or pastes into a
  conversation, and have no entropy threshold. A gitleaks allowlist never
  cancels a finding of theirs.

  Each rule is a map:

    * `:id`
    * `:regex`, a PCRE pattern, compiled with `:unicode` (`\\w` and `\\b`
      stay ASCII, as in gitleaks)
    * `:keywords`, casefolded words of which the text must hold one for
      the rule to run
    * `:secret`, the names of the groups to mask; every one that matched
      something is masked
    * `:extend` (optional), what to take after the match: `:named` takes
      the YAML block under a name whose value is empty or a block
      indicator, or else the next line; `:header` does the same and also
      takes the lines a header's value goes on to after a trailing comma
    * `:require` (optional), a pattern a masked value must match
    * `:allow` (optional), values that are left alone: `:empty` is an
      empty value, `null`, `nil`, `none`, `true`, `false` or a marker
    * `:marker` (optional), `:key` for `[private key redacted]`

  A value in quotes runs to the same quote with the same number of
  backslashes before it, so a value whose quotes JSON escaped once or
  more ends where it does; an apostrophe followed by a letter (`don't`)
  does not close a value in single quotes. A quote written `\\u0022` or
  `\\u0027` counts as one.

  No pattern matches a run of name characters before the word that marks
  a secret: it matches that word and what follows. A long dotted name
  then costs nothing, where a pattern that tried every start of the name
  took time that grew with the square of its length.

  A change here changes `Joseph.Secrets.version/0`, and the history is
  masked again at the next boot.
  """

  # Words a secret's name ends in, any case. A name ends where the next
  # character is not a letter, digit, `_`, `.` or `-`, so `tokens`,
  # `max_tokens` and `token_url` are not names of secrets.
  @words "pass(?:word|wd|phrase)|secret|token|credentials?|api[_.-]?key|apikey|" <>
           "(?:private|secret|signing|access|encryption|master)[_.-]?key"

  # A secret's name: one of the words, or a capitalised name ending in
  # KEY (`X-SIGNING-KEY`, `STRIPE_KEY`).
  @name "(?:(?i:#{@words})|(?<![a-z])KEY)(?![\\w.-])"

  @header_name "(?i:(?:proxy[_-]?)?authori[sz]ation)(?![\\w.-])"

  # Schemes an Authorization header names before its credentials. With
  # any other first word, the whole value is taken, that word included.
  @schemes "aws4-hmac-sha256|scram-sha-256|scram-sha-1|sharedkeylite|privatetoken|" <>
             "sharedkey|signature|concealed|negotiate|api-key|sso-key|bearer|digest|" <>
             "mutual|apikey|splunk|basic|token|vapid|oauth|hoba|ntlm|dpop|gnap|hmac|aws|key"

  # The quote that may close a quoted name, however deep JSON escaped it.
  @close_name "(?:\\\\*[\"'`]|\\\\+u00(?:22|27))?"

  # A value in double quotes or backticks: to the same quote with the
  # same number of backslashes (not one more), over lines if need be, or
  # to the end of the text when it never closes. What runs on from the
  # closing quote with no break is taken too.
  @double "(?<bq>\\\\*)(?<qc>[\"`]|(?<=\\\\)u0022)" <>
            "(?<q>(?:(?!(?<!\\\\)\\k<bq>\\k<qc>)[\\s\\S])*)" <>
            "(?:(?<!\\\\)\\k<bq>\\k<qc>(?<qt>[^\\s,;:)\\[\\]}\"'`\\\\]*)|\\z)"

  # A value in single quotes, closed by a quote that no letter or digit
  # follows.
  @single "(?<bs>\\\\*)(?<sc>'|(?<=\\\\)u0027)" <>
            "(?<s>(?:(?!(?<!\\\\)\\k<bs>\\k<sc>(?![A-Za-z0-9]))[\\s\\S])*)" <>
            "(?:(?<!\\\\)\\k<bs>\\k<sc>|\\z)"

  # A value that begins with a bracket, and not with a marker: the rest
  # of the line.
  @bracket "(?!\\[(?:private key )?redacted\\])(?<br>[\\[{][^\\r\\n]*)"

  # The rest of the line.
  @line "(?<l>[^\\s\"'`][^\\r\\n]*)"

  # Nothing more on the line.
  @empty "(?<e>)(?=\\r?\\n|\\z)"

  # A value with no quotes after a bare `=`, as a shell or an address
  # writes it: up to white space, a quote, `; , & )` or an escape.
  @word "(?<w>(?:[^\\s\"'`;,&)\\\\]|\\\\(?![nrt\"'`\\\\]))+)"

  # A marker this scanner wrote, standing alone as the value: left as it
  # is, so that masking twice changes nothing. A value that only begins
  # with one is not this.
  @marker "\\[(?:private key )?redacted\\]"

  # An operator after which a value runs to the end of the line: `:` and
  # its kin, or `=` with space on either side.
  @line_op "(?:[ \\t]*(?::=|=>|\\?=|:(?![:/]))[ \\t]*|[ \\t]+={1,3}[ \\t]*|={1,3}[ \\t]+)"

  @doc "Joseph's rules, as described in the moduledoc."
  def definitions do
    [
      %{
        id: "joseph-named-secret",
        # After `:` or a spaced `=` (`lop`) the value runs to the end of
        # the line; after a bare `=` it is a word.
        regex:
          @name <>
            @close_name <>
            "(?:(?<lop>" <>
            @line_op <>
            ")|={1,3})(?:" <>
            @double <>
            "|" <>
            @single <>
            "|" <>
            @bracket <>
            "|(?(<lop>)(?:" <>
            @marker <>
            "(?=[ \\t]*(?:\\r?\\n|\\z))|" <>
            @line <>
            ")|(?:" <>
            @marker <> "(?=[\\s\"'`;,&)\\\\]|\\z)|" <> @word <> "))|" <> @empty <> ")",
        keywords: ["pass", "secret", "token", "credential", "key"],
        secret: ["q", "qt", "s", "br", "l", "w"],
        extend: :named,
        allow: :empty
      },
      %{
        id: "joseph-secret-option",
        regex:
          "(?i:--[a-z0-9_-]*(?:pass(?:word|wd|phrase)?|secret|token|api[_-]?key|apikey|credentials?))" <>
            "(?![\\w.-])[ \\t]+(?:" <>
            @double <> "|" <> @single <> "|" <> @marker <> "(?=\\s|\\z)|(?<w>(?!-)[^\\s\"'`]+))",
        keywords: ["--"],
        secret: ["q", "qt", "s", "w"],
        allow: :empty
      },
      %{
        id: "joseph-authorization",
        # A header written inside quotes (`-H "Authorization: ..."`) ends
        # at the quote that closes them (`oq`, with JSON's backslashes).
        regex:
          "(?<oq>\\\\*[\"'])?" <>
            @header_name <>
            @close_name <>
            "(?:[ \\t]*(?::=|=>|:(?![:/]))[ \\t]*|[ \\t]*=[ \\t]*)(?:" <>
            "(?<bq>\\\\*)(?<qc>[\"`]|(?<=\\\\)u0022)(?:(?i:#{@schemes})[ \\t]+)?" <>
            "(?<q>(?:(?!(?<!\\\\)\\k<bq>\\k<qc>)[\\s\\S])*)(?:(?<!\\\\)\\k<bq>\\k<qc>|\\z)" <>
            "|(?<bs>\\\\*)(?<sc>'|(?<=\\\\)u0027)(?:(?i:#{@schemes})[ \\t]+)?" <>
            "(?<s>(?:(?!(?<!\\\\)\\k<bs>\\k<sc>(?![A-Za-z0-9]))[\\s\\S])*)(?:(?<!\\\\)\\k<bs>\\k<sc>|\\z)" <>
            "|(?:(?i:#{@schemes})[ \\t]+)?" <>
            "(?(<oq>)(?<lq>(?:(?!(?<!\\\\)\\k<oq>)[^\\r\\n])+)|" <>
            @line <>
            ")|" <> @empty <> ")",
        keywords: ["authori"],
        secret: ["q", "s", "lq", "l"],
        extend: :header,
        allow: :empty
      },
      %{
        id: "joseph-bearer",
        regex: "(?i:\\b(?:bearer|basic)[ \\t]+)(?<t>[A-Za-z0-9._~+/=:-]{8,})",
        keywords: ["bearer", "basic"],
        secret: ["t"],
        # A digit, a symbol or a capital after the first letter, so that
        # "basic understanding" and "Basic Authentication" stay.
        require: "\\A.+[A-Z0-9._~+/=:-]"
      },
      %{
        id: "joseph-address-password",
        regex:
          "(?i:\\b[a-z][a-z0-9+.-]{0,30}://)[^\\s/:@\"'<>\\\\]{0,256}:(?<p>[^\\s/\"'<>\\\\]{1,512})@",
        keywords: ["://"],
        secret: ["p"]
      },
      %{
        id: "joseph-private-key",
        regex:
          "(?i)(?<k>-----BEGIN[ A-Z0-9_-]{0,100}PRIVATE KEY(?: BLOCK)?-----[\\s\\S]*?" <>
            "(?:-----END[ A-Z0-9_-]{0,100}PRIVATE KEY(?: BLOCK)?-----|\\z))",
        keywords: ["private key"],
        secret: ["k"],
        marker: :key
      }
    ]
  end

  @doc """
  A pattern that matches a whole name, such as a JSON member's, that is
  a secret's: it ends in one of the words, is a capitalised name ending
  in `KEY`, or is an Authorization header's.
  """
  def name_pattern,
    do: "(?:(?i:#{@words}|(?:proxy[_-]?)?authori[sz]ation)|(?<![a-z])KEY)\\z"

  @doc "A pattern that matches a whole name that is an Authorization header's."
  def header_pattern, do: "\\A(?i:(?:proxy[_-]?)?authori[sz]ation)\\z"

  @doc """
  A pattern for a header value that begins with a known scheme and then
  its credentials, capturing the scheme.
  """
  def scheme_pattern, do: "\\A((?i:#{@schemes}))[ \\t]+\\S"

  @doc """
  A pattern for a line that names something of its own (`PORT=4000`,
  `port: 1`, `- name: x`), which is not taken as the value of a name that
  ended the line before it.
  """
  def names_own, do: "\\A[ \\t]*(?:-[ \\t]+)?[\\w.$@\"'-]+[ \\t]*(?::|=)"

  @doc "Values a rule with `allow: :empty` leaves alone, whole and in any case."
  def empty_values,
    do: "\\A(?i:|null|nil|none|true|false|\\[redacted\\]|\\[private key redacted\\])\\z"
end
