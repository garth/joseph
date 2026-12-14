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
  # `API key` may be written with a space, as it is in prose; the other
  # two-word names may not, so that "A private key: ..." stays.
  @words "pass(?:word|wd|phrase)|secret|token|credentials?|api[ _.-]?key|apikey|" <>
           "(?:private|secret|signing|access|encryption|master|licen[cs]e)[_.-]?key|" <>
           "secret[_.-]?key[_.-]?base"

  # Short names. `pw` and `pwd` mark a password as a whole word or after
  # a separator (`PWD=`, `db_pw:`), never inside a word. `pass` does after
  # a separator (`DB_PASS`), before a bare `=` (`PASS=x`) or as the first
  # word of a line (`pass: x`, `- pass: x`) or in quotes (`"pass": "x"`),
  # but not in a sentence ("tests pass: all green") or Go's test output
  # (`--- PASS: TestName`).
  @short "(?:(?<![A-Za-z0-9])(?i:pwd|pw)|(?<=[_.-])(?i:pass)|" <>
           "(?<![A-Za-z0-9])(?i:pass)(?==)|(?<=[\"'`])(?i:pass)(?=\\\\*[\"'`])|" <>
           "(?m:^)[ \\t]*(?:[-*][ \\t]+)?(?i:pass))"

  # A secret's name: one of the words, a short name, or a capitalised
  # name ending in KEY (`X-SIGNING-KEY`, `STRIPE_KEY`). Markdown emphasis
  # may close round it (`**Password**:`, `_password_:`).
  @name "(?:(?i:#{@words})|(?<![a-z])KEY|#{@short})" <>
          "(?:(?![\\w.-])(?:\\*{1,3}|~~)?|_{1,3}(?![\\w.-]))"

  # Space within a line: a space, a tab, and the Unicode spaces a phone or
  # a word processor puts in (no-break, thin, ideographic, zero-width).
  @hs "[ \\t\\x{00A0}\\x{2000}-\\x{200B}\\x{202F}\\x{205F}\\x{2060}\\x{3000}\\x{FEFF}]"

  # The same, inside a negated class.
  @hs_chars "\\x{00A0}\\x{2000}-\\x{200B}\\x{202F}\\x{205F}\\x{2060}\\x{3000}\\x{FEFF}"

  # A colon, ASCII (not `::` or `://`) or full-width.
  @colon "(?::(?![:/])|\\x{FF1A}|\\x{FE55})"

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
  @word "(?<w>(?:[^\\s\"'`;,&)\\\\#{@hs_chars}]|\\\\(?![nrt\"'`\\\\]))+)"

  # A marker this scanner wrote, standing alone as the value: left as it
  # is, so that masking twice changes nothing. A value that only begins
  # with one is not this.
  @marker "\\[(?:private key )?redacted\\]"

  # An operator after which a value runs to the end of the line: `:` and
  # its kin (full-width too), or `=` with space on either side, then any
  # Markdown emphasis that closes after it (`**Password:** x`).
  @line_op "(?:#{@hs}*(?::=|=>|\\?=|#{@colon})#{@hs}*|#{@hs}+={1,3}#{@hs}*|={1,3}#{@hs}+|" <>
             "#{@hs}*\\x{FF1D}#{@hs}*)(?:(?:\\*{1,3}|_{1,3})#{@hs}*)?"

  # An argument of a command: quoted, or a word.
  @arg "(?:\"[^\"\\r\\n]*\"|'[^'\\r\\n]*'|[^\\s\"'|;&<>]+)"

  # A command's password option's value, straight after the option.
  @option_value "(?:\"(?<q>[^\"\\r\\n]*)\"|'(?<s>[^'\\r\\n]*)'|(?<w>[^\\s\"'`|;&<>]+))"

  # The same, with group names of its own, for a second command in one
  # pattern.
  @option_value2 "(?:\"(?<q2>[^\"\\r\\n]*)\"|'(?<s2>[^'\\r\\n]*)'|(?<w2>[^\\s\"'`|;&<>]+))"

  # The names of long options that take a secret.
  @option_words "pass(?:word|wd|phrase)?|secret|token|api[_-]?key|apikey|credentials?|cookie"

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
        keywords: ["pass", "secret", "token", "credential", "key", "pw"],
        secret: ["q", "qt", "s", "br", "l", "w"],
        extend: :named,
        allow: :empty
      },
      %{
        id: "joseph-secret-option",
        # The value follows a space, or, in an argument list written as
        # JSON (`"--token", "x"`), a quote, a comma and a quote.
        regex:
          "(?i:--[a-z0-9_-]*(?:#{@option_words}))" <>
            "(?![\\w.-])(?:[ \\t]+|\\\\*[\"'][ \\t]*,[ \\t]*(?=\\\\*[\"']))(?:" <>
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
      },
      %{
        id: "joseph-provider-token",
        # Tokens gitleaks has no rule for: every Anthropic key and OAuth
        # token (`sk-ant-oat01-`, `sk-ant-ort01-`, `sk-ant-api03-` of any
        # length) and Tailscale keys (`tskey-auth-`, `tskey-api-`). The
        # token runs as far as its characters do, so what follows it
        # (a full stop, a bracket, a slash) does not matter.
        regex:
          "(?<![A-Za-z0-9_-])(?<t>sk-ant-[a-z]{2,12}[0-9]{2}-[A-Za-z0-9_-]{16,}|" <>
            "tskey-[a-z]{2,12}-[A-Za-z0-9_-]{8,})",
        keywords: ["sk-ant-", "tskey-"],
        secret: ["t"]
      },
      %{
        id: "joseph-cookie",
        # A Cookie or Set-Cookie header: everything after the colon, from
        # the first `name=value` to the end of the line or the quote that
        # closes the header.
        regex:
          "(?i:(?<![\\w-])(?:set-)?cookie)" <>
            @close_name <>
            "[ \\t]*:[ \\t]*(?:\\\\*[\"'`])?(?<c>[^\\s=;,\"'`\\\\]+=[^\\r\\n\"'`\\\\]*)",
        keywords: ["cookie"],
        secret: ["c"]
      },
      %{
        id: "joseph-address-token",
        # A token as the user of an address, with no password after it
        # (`https://<token>@github.com/...`): sixteen characters or more,
        # with a letter and a digit, so that `git@` and a name stay.
        regex: "(?i:\\b[a-z][a-z0-9+.-]{0,30}://)(?<u>[A-Za-z0-9._~%+-]{16,256})@",
        keywords: ["://"],
        secret: ["u"],
        require: "\\A(?=[^0-9]*[0-9])(?=[^A-Za-z]*[A-Za-z])"
      },
      %{
        id: "joseph-query-secret",
        # A query parameter that carries a secret: a signature, a token,
        # a key or a password (`?sig=`, `&X-Amz-Signature=`, `?key=`).
        regex:
          "[?&;](?i:sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|" <>
            "x-goog-signature|x-goog-credential|token|access_token|refresh_token|id_token|" <>
            "auth|key|api_key|apikey|api-key|secret|client_secret|password|passwd|pwd|pw|" <>
            "pass)=(?<w>[^&#\\s\"'<>`\\\\]+)",
        keywords: ~w(sig= signature= credential= token= auth= key= secret= password= passwd=
                     pwd= pw= pass=),
        secret: ["w"],
        allow: :empty
      },
      %{
        id: "joseph-command-password",
        # A password written straight after `-p` in a MySQL or MariaDB
        # client (`mysql -u root -pX`; `-p X` asks for one instead), or
        # after `-p` with or without a space in sshpass, within sixteen
        # arguments of the command, so that each start costs a bounded
        # amount of work.
        regex:
          "(?i:\\b(?:mysql(?:dump|admin|import|show|check|pump|slap)?|" <>
            "mariadb(?:-?dump|-?admin)?))(?:[ \\t]+(?!-p)" <>
            @arg <>
            "){0,16}?[ \\t]+-p" <>
            @option_value <>
            "|(?i:\\bsshpass)(?:[ \\t]+(?!-p)" <>
            @arg <>
            "){0,16}?[ \\t]+-p[ \\t]*" <>
            @option_value2,
        keywords: ["mysql", "mariadb", "sshpass"],
        secret: ["q", "s", "w", "q2", "s2", "w2"]
      },
      %{
        id: "joseph-table-secret",
        # A Markdown table row whose first cell names a secret, with its
        # value in the second: one word with a digit, a symbol or a capital
        # after its first character, or a code span, so that a description
        # or a type (`string`) stays. The row must begin its line with a
        # pipe, so that alternatives in a pattern (`a|token|b`) are no row.
        regex:
          "(?m:^)[ \\t]*\\|[ \\t]*(?:\\*\\*|__|`)?[A-Za-z0-9 _.-]{0,40}?(?:(?i:#{@words})|(?<![a-z])KEY|" <>
            @short <>
            ")(?:\\*\\*|__|`)?[ \\t]*\\|[ \\t]*(?:`(?<c>[^`\\r\\n|]+)`|(?<w>[^\\s|`]{4,}))" <>
            "[ \\t]*(?=\\|)",
        keywords: ["pass", "secret", "token", "credential", "key", "pw"],
        secret: ["c", "w"],
        require: "\\A.+[A-Z0-9._~+/=:!@#$%^&*-]",
        allow: :empty
      }
    ]
  end

  @doc """
  A pattern that matches a whole name, such as a JSON member's, that is
  a secret's: it ends in one of the words, is a capitalised name ending
  in `KEY`, or is an Authorization header's.
  """
  def name_pattern,
    do:
      "(?:(?i:#{@words}|(?:proxy[_-]?)?authori[sz]ation)|(?<![a-z])KEY|" <>
        "(?:\\A|(?<=[_.-]))(?i:pwd|pw|pass))\\z"

  @doc """
  A pattern that matches a whole name whose value is a secret when it is
  a string: a cookie's or a session's (`{"session": "..."}`). An object
  under such a name is walked as any other.
  """
  def string_name_pattern, do: "\\A(?i:(?:set-)?cookies?|session|sessionid|sessid|sid)\\z"

  @doc """
  A pattern that matches a whole argument that is a long option taking a
  secret (`--token`, `-password`), whose value is the next argument.
  """
  def option_pattern, do: "\\A-{1,2}(?i:[a-z0-9_-]*(?:#{@option_words}))\\z"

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
