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
    * `:require` (optional), a pattern a masked value must match, or a
      map of such patterns by group name, for the groups that need one
    * `:reject` (optional), a pattern a masked value must not match: a
      value that does is left alone (a count after `pass:`, a type in a
      table)
    * `:record` (optional), how a rule finds a name/value record, whose
      groups `nk`, `pn` and `vk` are the member that holds the name, the
      name and the member that holds the value: `:json` or `:yaml` for a
      rule that finds one member and has the scanner look for the other,
      `:pair` or `:plain` for one that finds both (see `records/0`)
    * `:near` (optional), a map from a group's name to pairs of patterns,
      one for the value and one, or a list of which all must match, for
      what stands near it; one pair must match. The second reads the
      value's line and three lines on either side of it, not counting
      blank ones and up to 20 that hold a login code alone
      (`code_line/0`), without their indentation and with a NUL where the
      value stands. It reads 600 bytes on each side at most, so what it
      costs is bounded
    * `:prose` (optional), a pattern for a value that runs to the end of
      the line and is left alone when an article stands before the name
      (`article_pattern/0`): "Fix the token: refresh on expiry"
    * `:query` (optional), `:skip` to leave a name (the group `nm`) that
      is a parameter of an address's query (`?token=abc`) to the query
      rule, which wants a value that looks like a secret
    * `:allow` (optional), values that are left alone: `:empty` is an
      empty value, `null`, `nil`, `none`, `true`, `false` or a marker
    * `:marker` (optional), `:key` for `[private key redacted]`
    * `:gate` (optional), a short pattern with no repeats that the text
      as written must hold, as well as a keyword, for the rule to run, so
      that other texts stay quiet and are not scanned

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

  # One group of four of the login code's alphabet, Crockford's base 32
  # in capitals (`Joseph.Auth`): no I, L, O or U.
  @code_group "[0-9A-HJKMNP-TV-Z]{4}"

  # What is no code though it is written as one: two times (`10AM-12PM`),
  # sizes (`A100-80GB`), quarters (`1Q24-4Q24`), the ends of a range
  # (`FY25-FY26`, `B204-B206`, `2025-2026`) or a ticket's key
  # (`TEST-1234`).
  @no_code "(?!(?i:[0-9]{2}[AP]M-?[0-9]{2}[AP]M|[0-9]{2}[GKMT]B-?.{4}|.{4}-?[0-9]{2}[GKMT]B|" <>
             "[0-9][HQ][0-9]{2}-?[0-9][HQ][0-9]{2}|[0-9]{2}[HQ][0-9]-?[0-9]{2}[HQ][0-9]|" <>
             "(?<px>[A-Z]{1,3})[0-9]+-?\\k<px>[0-9]+|(?:[A-Z]{4}|[0-9]{4})-?[0-9]{4})\\z)"

  # The shape of the codes the server makes, in any case, with the dash or
  # without: a digit and a letter in each group, and none of the above.
  @code_shape "\\A" <>
                @no_code <>
                "(?=.{0,3}[0-9])(?=.{0,3}[A-Za-z]).{4}-?(?=.{0,3}[0-9])(?=.{0,3}[A-Za-z]).{4}\\z"

  # Any other code, such as one of letters only.
  @code_likely "\\A" <> @no_code

  # What stands straight before the number of a thing that is not a
  # login, which may have the shape of a code: an error, a part, a
  # version, an order (`error code 12AB-34CD`, `part 12AB-34CD`,
  # `firmware 3A4B-5C6D`). Each is a lookbehind put after "code" or after
  # the code itself, so that the words that would make it one do not
  # count. They come after what they look behind and after a lookahead for
  # the rest, so that PCRE tries them only where a code may be found, not
  # at every byte or every "code".
  @thing_number "(?<![A-Za-z])(?i:error|status|exit|return|part|product|model|order|firmware|" <>
                  "version|serial|sku|item|build|revision|batch|lot|invoice|tracking|ticket|" <>
                  "issue|case|reference|ref)"
  @not_thing_code "(?<!#{@thing_number}[ \\t]{1,3}(?i:codes?))"
  @thing_nul "\\x00(?<!#{@thing_number}(?:[ \\t]{1,3}(?i:codes?|numbers?|no\\.?|ids?))?" <>
               "[ \\t]{0,3}[:#]?[ \\t]{0,3}\\x00)"

  # What stands near a code, where the code itself is a NUL (`:near`): the
  # words for a login; "is" or what stands for it, with quotes or Markdown;
  # "code is"; "code:" at the end of the line above; and "is the code".
  @near_login "(?i:log|sign)(?<![A-Za-z](?i:log))(?<![A-Za-z](?i:sign))(?i:g?ed|g?ing)?[ _-]?" <>
                "(?i:in(?:s|to)?)(?![a-z])"
  @code_quote "[\"'`*_\\\\ \\t]*"
  @is "(?:[:=]|\\b(?i:is|was|are)\\b:?)" <> @code_quote
  @code_is "(?i:codes?)" <> @code_quote <> @is
  @code_above "(?i:codes?)\\b(?=[^\\n]{0,120}:[^A-Za-z0-9\\n]{0,8}\\n)#{@not_thing_code}" <>
                "[^\\n]{0,120}:[^A-Za-z0-9\\n]{0,8}\\n[^A-Za-z0-9\\n]{0,8}"
  @is_code "\\x00" <>
             @code_quote <>
             "(?i:is|was)[ \\t]+(?i:the|your|my|a|our)[ \\t]+[^\\n.;,]{0,24}?(?i:code)\\b"

  # What says that a code as it is printed is one when "login" is nowhere
  # near: "code" before it on its line (a character's code point is none),
  # a word for handing it over straight before it ("try X", "here it is:
  # X"), or after it that it expires, where it goes ("on the phone") or
  # where it came from ("from Joseph").
  @code_word "(?<![A-Za-z])(?i:codes?)(?![A-Za-z]|[ -]?(?i:point))(?=[^\\n]{0,40}\\x00)" <>
               "#{@not_thing_code}[^\\n]{0,40}#{@thing_nul}"
  @code_handed "(?<![A-Za-z])(?i:try|use|type|enter|paste|got|get|sen[dt]|gave|give|says|shows|" <>
                 "(?:here|it|this|that)(?:[ \\t]+it)?(?:[ \\t]+is|['\u2019]s)?)" <>
                 "(?:[ \\t]+(?i:me|you|us|it|this|that))?[ \\t]*:?" <> @code_quote <> "\\x00"
  @code_used "#{@thing_nul}[^\\n]{0,60}?(?<![A-Za-z])" <>
               "(?i:expire[sd]?|valid[ \\t]+(?:for|until)|works[ \\t]+once|" <>
               "(?:from|for|in|into|to)[ \\t]+joseph|" <>
               "(?:on|in|into)[ \\t]+(?:the|my|your|this|that|an?)[ \\t]+(?:new[ \\t]+|other[ \\t]+)?" <>
               "(?:i?phone|tablet|ipad|laptop|computer|browser|page|app|device))(?![A-Za-z])"

  # A line of a list of codes: a code alone, after a bullet or a number.
  # The lines near a code are counted without these (`:near`), so that the
  # words above a list count for each code in it.
  @code_line "\\A[^A-Za-z0-9]*(?:[0-9]{1,3}[^A-Za-z0-9-]{1,4})?(?i:#{@code_group}-#{@code_group})[^A-Za-z0-9]*\\z"

  # Short names. `pw` and `pwd` mark a password as a whole word or after
  # a separator (`pwd=`, `db_pw:`, `DB_PWD=`), never inside a word; `PWD`
  # in capitals and alone is the shell's working directory, and no name.
  # `pass` does after a separator (`DB_PASS`), before a bare `=` (`PASS=x`)
  # or as the first word of a line (`pass: x`, `- pass: x`) or in quotes
  # (`"pass": "x"`), but not in a sentence ("tests pass: all green") or
  # Go's test output (`--- PASS: TestName`). These words also name counts,
  # results and folders, so a value under one is masked only when it
  # looks like a secret (`@plain_value`).
  # The form that begins a line (`@short_line`) has a rule of its own:
  # beside the others it had PCRE try every space in the text as the start
  # of a match, and alone it is tried only where a line begins.
  @short_word "(?:(?<![A-Za-z0-9])(?:(?<=[_.-])(?i:pwd)|(?!PWD)(?i:pwd)|(?i:pw))|" <>
                "(?<=[_.-])(?i:pass)|" <>
                "(?<![A-Za-z0-9])(?i:pass)(?==)|(?<=[\"'`])(?i:pass)(?=\\\\*[\"'`]))"
  @short_line "(?m:^)[ \\t]*(?:[-*][ \\t]+)?(?i:pass)"
  @short "(?:" <> @short_word <> "|" <> @short_line <> ")"

  # Markdown emphasis that may close round a name (`**Password**:`,
  # `_password_:`).
  @name_end "(?:(?![\\w.-])(?:\\*{1,3}|~~)?|_{1,3}(?![\\w.-]))"

  # A secret's name: one of the words or a capitalised name ending in KEY
  # (`X-SIGNING-KEY`, `STRIPE_KEY`).
  @name "(?:(?i:#{@words})|(?<![a-z])KEY)" <> @name_end

  # A value under a short name or a short option that is no secret: one
  # that begins with a number or a count (`2314`, `12,345`, `8080:80`,
  # `100%`, `2314 tests`, `12.4k left`) or a path (`/home/garth`, `~/src`, `.`,
  # `test/joseph/x_test.exs`), or a word of letters followed by more words
  # (`lint, format, tests`). A word with a digit or a symbol followed by
  # more ("x7#q to Bob") is a secret in a sentence.
  @plain_value "\\A(?:(?:[+-]?[0-9][0-9,._:]*(?:%|[A-Za-z]{1,2}(?=\\s))?|(?:~|\\.{1,2})?/\\S*|~|\\.{1,2}|" <>
                 "[\\w.-]+(?:/[\\w.-]+)*/[\\w.-]*\\.[A-Za-z][A-Za-z0-9]{0,7})(?:\\s[\\s\\S]*)?|" <>
                 "[A-Za-z]+[,.;:!?]?\\s[\\s\\S]*)\\z"

  # A word that can stand before a secret's name in a sentence, and the
  # words of a sentence, at least one of them a word no password is made
  # of: "the token: refresh on expiry" is prose, "the password: x7#q" is
  # not.
  @article "(?<![\\w])(?i:the|an|a|my|our|your|this|that|its|their)[ \\t]+\\z"
  @prose "\\A(?=[\\s\\S]*\\b(?:on|in|at|to|for|of|and|or|but|the|a|an|with|from|after|before|" <>
           "by|is|are|was|were|be|been|when|if|then|not|into|over|until|via|per|as|it|its|" <>
           "this|that|so|we|you|they|need|needs|should|will|can)\\b)" <>
           "[a-z]+(?:,?[ \\t]+[a-z]+)+[.!?]?\\z"

  # Space within a line: a space, a tab, and the Unicode spaces a phone or
  # a word processor puts in (no-break, thin, ideographic, zero-width).
  @hs "[ \\t\\x{00A0}\\x{2000}-\\x{200D}\\x{202F}\\x{205F}\\x{2060}\\x{3000}\\x{FEFF}]"

  # The same, inside a negated class.
  @hs_chars "\\x{00A0}\\x{2000}-\\x{200D}\\x{202F}\\x{205F}\\x{2060}\\x{3000}\\x{FEFF}"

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
  # writes it: up to white space, a quote, `; , )`, an escape of one
  # backslash (a longer one is the value's own backslash) or an `&`
  # that begins the next parameter of a query (`&next=`) or the shell's
  # `&&`; any other `&` is part of the value (`password=Tr0ub4dor&3x`).
  @word "(?<w>(?:[^\\s\"'`;,&)\\\\#{@hs_chars}]|\\\\(?![nrt\"'`\\\\])|\\\\{2,}+(?![\"'`\\s])|&(?!&|[A-Za-z0-9_.\\[\\]-]{0,64}=))+)"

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

  # A command's password option's value, straight after the option: in
  # quotes, which a log may have escaped (`-p\\"x\\"`), to the same quote
  # with the same backslashes, or a word.
  @option_value "(?:(?<qb>\\\\*)\"(?<q>(?:(?!\\k<qb>\")[^\\r\\n])*)\\k<qb>\"|" <>
                  "(?<sb>\\\\*)'(?<s>(?:(?!\\k<sb>')[^\\r\\n])*)\\k<sb>'|(?<w>[^\\s\"'`|;&<>]+))"

  # The names of long options that take a secret.
  @option_words "pass(?:word|wd|phrase)|secret|token|api[_-]?key|apikey|credentials?|cookie"

  # An option that turns a secret off, and so takes no value:
  # `--no-password`, `--skip-password`, `--without-password`,
  # `--disable-password`, `--ignore-password`, with the word at the start
  # of the option or after a `-` or `_` (`--mysql-skip-password`). The
  # word must come straight before the secret's word, which ends the
  # option: `--disable-auth-token x` and `--skip-verify-token x` take a
  # token. An option that asks for a secret (`--ask-password`,
  # `--prompt-token`) may be given one, so it is not one of these.
  @option_off "(?!(?i:(?:[a-z0-9]+[_-])*(?:no|skip|without|disable|ignore)[_-]" <>
                "(?:#{@option_words})(?![\\w.-])))"

  # Short option names, whose value is masked only when it looks like a
  # secret (`--pass 2` is a count).
  @short_option_words "pass|pwd|pw"

  # Words a table's second cell holds that name a type or a state, not a
  # secret.
  @table_words "string|str|text|varchar2?|n?varchar|char|integer|int|bigint|smallint|boolean|" <>
                 "bool|bytes|bytea|binary|blob|json|jsonb|uuid|number|float|double|decimal|" <>
                 "date|datetime|timestamp|timestamptz|required|optional|secret|hidden|masked|" <>
                 "redacted|missing|unset|none|null|n/a|todo|tbd|yes|no|value|values|bearer|" <>
                 "basic|digest|any|unknown|default|empty|generated|rotated|expired|valid|invalid"

  # A table cell's value that is no secret: a number, a capitalised name
  # (`AWS_SECRET_ACCESS_KEY`, `VALUE`, `TEXT`), anything with brackets
  # (`VARCHAR(255)`, `String.t()`), an atom (`:string`), a module
  # (`Joseph.Secrets`) or one of the words above.
  @table_plain "\\A(?:[+-]?[0-9][0-9,._]*%?|[A-Z]+(?:_[A-Z0-9]+)*|[^()]*\\([^()]*\\)[^()]*|" <>
                 ":[a-z_]\\w*|[A-Z]\\w*(?:\\.[A-Z]\\w*)+|(?i:#{@table_words}))\\z"

  # The characters of a query value: those an address leaves unescaped,
  # with `$ ( ) @ ! * ,` and without the separators. One that ends the value is
  # never prose's punctuation, so a full stop or the closing bracket of a
  # Markdown link after an address stays out of it.
  @query_chars "A-Za-z0-9%._~+/=:$()@!*,-"
  @query_end "A-Za-z0-9%_~+/=-"

  # A query value that can be a secret: six characters or more with a
  # letter, and a digit or sixteen characters (`?key=value`, `?auth=1` and
  # `?token=abc` stay).
  @query_value "\\A(?=[\\s\\S]*[A-Za-z])(?=[\\s\\S]*[0-9]|[\\s\\S]{16})[#{@query_chars}]{6,}\\z"

  # How a call begins in code (`itemgetter(1)`).
  @call "[A-Za-z_][\\w.]*\\("

  # Cookie attributes, which begin no cookie of their own
  # (`Set-Cookie: SameSite=Lax is required`).
  @cookie_attributes "samesite|path|domain|expires|max-age|secure|httponly|partitioned|priority"

  @doc "Joseph's rules, as described in the moduledoc."
  def definitions do
    [
      %{
        id: "joseph-named-secret",
        # After `:` or a spaced `=` (`lop`) the value runs to the end of
        # the line; after a bare `=` it is a word. After an article ("the
        # token: refresh on expiry") a value of plain words is prose.
        # The scanner looks for the article before the name it found
        # (`article_pattern/0`), which costs less than an article in the
        # pattern, tried at nearly every letter.
        regex: named(@name),
        keywords: ["pass", "secret", "token", "credential", "key"],
        secret: ["q", "qt", "s", "br", "l", "w"],
        extend: :named,
        allow: :empty,
        prose: @prose,
        query: :skip
      },
      %{
        id: "joseph-short-secret",
        # The same after a short name (`pw: x`, `DB_PASS=x`), whose value
        # must look like a secret.
        regex: named(@short_word <> @name_end),
        keywords: ["pass", "pw"],
        secret: ["q", "qt", "s", "br", "l", "w"],
        extend: :named,
        allow: :empty,
        reject: @plain_value,
        query: :skip
      },
      %{
        id: "joseph-short-secret-line",
        # The same after `pass` as the first word of a line.
        regex: named(@short_line <> @name_end),
        keywords: ["pass"],
        secret: ["q", "qt", "s", "br", "l", "w"],
        extend: :named,
        allow: :empty,
        reject: @plain_value
      },
      %{
        id: "joseph-secret-option",
        # The value follows a space, or, in an argument list written as
        # JSON (`"--token", "x"`), a quote, a comma and a quote. An
        # option that turns the secret off (`--no-token`,
        # `--skip-password`) takes no value (`@option_off`).
        # A run of dashes is one start, and the words before the secret's
        # are bounded and hold no `--`, where the option that the secret's
        # word ends begins, so a rule drawn with dashes, or a line of
        # options, is read in time.
        regex:
          option(
            "(?i:(?<!-)-{2,}+#{@option_off}(?![a-z0-9_-]{0,250}?--)[a-z0-9_-]{0,250}" <>
              "(?:#{@option_words}))"
          ),
        keywords: ["--"],
        secret: ["q", "qt", "s", "w"],
        allow: :empty
      },
      %{
        id: "joseph-short-option",
        regex: option("(?i:--(?:#{@short_option_words}))"),
        keywords: ["--pass", "--pw"],
        secret: ["q", "qt", "s", "w"],
        allow: :empty,
        reject: @plain_value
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
        # (a full stop, a bracket, a slash) does not matter. The scanner
        # reads Markdown's underscores round a token as spaces
        # (`_sk-ant-..._`).
        regex:
          "(?<![A-Za-z0-9_-])(?<t>sk-ant-[a-z]{2,12}[0-9]{2}-[A-Za-z0-9_-]{16,}|" <>
            "tskey-[a-z]{2,12}-[A-Za-z0-9_-]{8,})",
        keywords: ["sk-ant-", "tskey-"],
        secret: ["t"]
      },
      %{
        id: "joseph-cookie",
        # A Cookie or Set-Cookie header: everything after the colon, from
        # the first `name=value` to the quote that closes the header
        # (`cq`, with JSON's backslashes), or else the end of the line, so
        # a value in quotes of its own goes too (`sid="x"`). A header that
        # begins with an attribute (`SameSite=Lax`) holds no cookie, nor
        # does one with no value of six characters (`chocolate=chip`).
        regex:
          "(?i:(?<![\\w-])(?:set-)?cookie)" <>
            @close_name <>
            "[ \\t]*:[ \\t]*(?<cq>\\\\*[\"'`])?" <>
            "(?!(?i:#{@cookie_attributes})(?:=|[ \\t;]|$))" <>
            "(?<c>[^\\s=;,\"'`\\\\]+=" <>
            "(?(<cq>)(?:(?!(?<!\\\\)\\k<cq>)[^\\r\\n])*|[^\\r\\n]*))",
        keywords: ["cookie"],
        secret: ["c"],
        require: "=(?:\\\\*[\"'])?[^\\s;,\"'`\\\\=]{6}"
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
        id: "joseph-login-link",
        # The token of this server's own login link
        # (`/login/link/<token>`, `Joseph.Auth.create_login_link/1`),
        # which logs a browser in for five minutes: 43 characters of
        # base64url. The slashes may be percent-encoded (`%2F`). A token
        # cut short by the end of a line goes on at the start of the next,
        # as a terminal wraps it, when the two parts make 43 characters,
        # so a word on the next line stays. Twenty characters or more of
        # one whose rest is missing go too.
        regex:
          "(?:/|%2[Ff])login(?:/|%2[Ff])link(?:/|%2[Ff])" <>
            "(?<t>[A-Za-z0-9_-]{43}(?![A-Za-z0-9_-])" <>
            "|#{wrapped_token(43)}|[A-Za-z0-9_-]{20,42}(?![A-Za-z0-9_-]))",
        keywords: ["login"],
        secret: ["t"]
      },
      %{
        id: "joseph-login-code",
        # The short code `joseph login` prints beside the link, which is
        # the same login, as it is printed: two groups of four from the
        # code's alphabet in capitals (`7K3M-QX9Z`). What stands near it
        # says whether it is a code (`:near`), so that a time, a range
        # and a model's name (`10AM-12PM`, `A100-80GB`) stay. It has no
        # keyword, so its gate keeps it from texts without such a code.
        regex: "(?<![0-9A-Za-z-])(?<c>#{@code_group}-#{@code_group})(?![0-9A-Za-z-])",
        keywords: [],
        gate: "#{@code_group}-#{@code_group}",
        secret: ["c"],
        near: %{
          "c" => [
            # A code of any shape that is said to be one: "login code: X",
            # or on the line after "enter this code:".
            {"", [@near_login, "(?:#{@code_is}|#{@code_above})\\x00"]},
            # Any but a ticket's key or a range, alone on its line, as
            # `joseph login` prints it, or on a line with "code".
            {@code_likely, [@near_login, "(?m:^)[^A-Za-z0-9\\n]*\\x00[^A-Za-z0-9\\n]*(?m:$)"]},
            {@code_likely, [@near_login, "(?i:code)s?\\b[^\\n]{0,40}\\x00"]},
            # The shape of the codes the server makes, near "login", with
            # nothing else in the text, before "is the code", on the line
            # after "code:", or beside the other words that go with a code.
            {@code_shape, @near_login},
            {@code_shape, "\\A[^A-Za-z0-9]*\\x00[^A-Za-z0-9]*\\z"},
            {@code_shape, @is_code},
            {@code_shape, @code_above <> "\\x00"},
            {@code_shape, @code_word},
            {@code_shape, @code_handed},
            {@code_shape, @code_used}
          ]
        }
      },
      %{
        id: "joseph-login-code-typed",
        # The code as a person may type it near "login", "log in" or
        # "sign in", which the login page takes too
        # (`Joseph.Auth.redeem/2`): in any case, and without its dash when
        # the text says it is a code (`the login code is 7k3mqx9z`). Only
        # the shape of the codes the server makes counts, so a word
        # (`type-safe`), a certificate (`x509-cert`) and a size
        # (`2048-byte`) stay.
        regex:
          "(?<![0-9A-Za-z-])(?i:(?<c>#{@code_group}-#{@code_group})|(?<d>#{@code_group}#{@code_group}))" <>
            "(?![0-9A-Za-z-])",
        keywords: [
          "login",
          "log in",
          "log-in",
          "logged in",
          "logging in",
          "sign in",
          "sign-in",
          "signin"
        ],
        gate: "(?i:#{@code_group}-?#{@code_group})",
        secret: ["c", "d"],
        near: %{
          "c" => [{@code_shape, @near_login}],
          "d" => [
            {@code_shape, [@near_login, @code_is <> "\\x00"]},
            # A commit's short id is eight characters of hexadecimal.
            {"\\A(?=.*[G-Zg-z])" <> @code_shape,
             [
               @near_login,
               "(?i:code)s?(?:\\b[^\\n.;,]{0,24}?#{@is}|[ \\t]+)\\x00|#{@is_code}"
             ]}
          ]
        }
      },
      # A query or fragment parameter that carries a secret.
      parameter("joseph-query-secret", "[?&#]"),
      # The same after a `;`, in an address's path (`;jsessionid=`), where
      # a call may be code: `sorted(a;key=itemgetter(1))`. It is a secret
      # unless it is a call: a bracket opens after a name, closes on its
      # line with nothing run on to it, and no address comes before it.
      Map.put(parameter("joseph-path-secret", ";"), :near, %{
        "w" => [
          {"\\A(?!#{@call})", ""},
          {"\\)[A-Za-z0-9]", ""},
          {"", "://[^\\s\\x00]*\\x00"},
          {"", "\\x00(?![^()\\n]*\\))"}
        ]
      }),
      command(
        "joseph-mysql-password",
        # A password written straight after `-p` in a MySQL or MariaDB
        # client (`mysql -u root -pX`; `-p X` asks for one instead).
        "mysql(?:dump|admin|import|show|check|pump|slap)?|mariadb(?:-?dump|-?admin)?",
        "-p",
        ["mysql", "mariadb"]
      ),
      command("joseph-sshpass-password", "sshpass", "-p[ \\t]*", ["sshpass"]),
      command(
        "joseph-login-password",
        "(?:docker|podman|nerdctl|buildah|skopeo|helm[ \\t]+registry)[ \\t]+login",
        "-p[ \\t]+",
        ["login"]
      ),
      command("joseph-redis-password", "redis-cli|valkey-cli|keydb-cli", "-a[ \\t]+", [
        "-cli"
      ]),
      command(
        "joseph-mongo-password",
        "mongosh|mongo|mongodump|mongorestore|mongoexport|mongoimport|mongostat|mongotop",
        "-p[ \\t]+",
        ["mongo"]
      ),
      command("joseph-7z-password", "7z|7za|7zz|7zr", "-p", ["7z"]),
      command("joseph-zip-password", "zip|zipcloak", "-P[ \\t]+", ["zip"]),
      command(
        "joseph-ldap-password",
        "ldapsearch|ldapadd|ldapmodify|ldapdelete|ldapwhoami|ldappasswd|ldapcompare|ldapmodrdn",
        "-w[ \\t]+",
        ["ldap"]
      ),
      command(
        "joseph-openssl-password",
        "openssl",
        "-pass(?:in|out|word)?[ \\t]+pass:",
        ["openssl"]
      ),
      command("joseph-smbclient-password", "smbclient|rpcclient", "-U[ \\t]*[^\\s%]+%", [
        "smb",
        "rpc"
      ]),
      Map.put(
        command("joseph-curl-cookie", "curl", "-b[ \\t]*", ["curl"]),
        # `-b` names a file, too: only `name=value` is a cookie.
        :require,
        "="
      ),
      %{
        id: "joseph-user-pass",
        # A password beside a user's name on one line
        # (`user: bob pass: x`, `login/pass: admin/x`).
        regex:
          "(?i:\\b(?:user(?:name)?|login|usr)[ \\t]*[:=][ \\t]*)[^\\s,;:=/]+[ \\t]*[,;]?[ \\t]+" <>
            "(?i:pass(?:wd|word)?|pwd|pw)[ \\t]*[:=][ \\t]*" <>
            @option_value <>
            "|(?i:\\b(?:user(?:name)?|login)/(?:pass(?:wd|word)?|pwd|pw)[ \\t]*:[ \\t]*)" <>
            "[^\\s/]+/(?<w2>[^\\s\"'`]+)",
        keywords: ["user", "login", "usr"],
        secret: ["q", "s", "w", "w2"],
        allow: :empty
      },
      %{
        id: "joseph-heading-secret",
        # A Markdown heading that is a secret's name, with the value on the
        # line under it: one word, so that a sentence stays.
        regex:
          "(?m:^)[ \\t]{0,3}[#]{1,6}[ \\t]+(?:\\*\\*|__)?(?:[A-Za-z0-9][A-Za-z0-9 _.-]{0,30}[ _.-])?" <>
            "(?:(?i:#{@words})|(?<![a-z])KEY)(?:\\*\\*|__)?[ \\t]*:?[ \\t]*(?<e>)(?=\\r?\\n)",
        keywords: ["pass", "secret", "token", "credential", "key"],
        secret: [],
        extend: :named,
        require: "\\A\\S{4,}\\z"
      },
      %{
        id: "joseph-table-secret",
        # A Markdown table row whose first cell names a secret, with its
        # value in the second: one word with a digit, a symbol or a capital
        # after its first character, or a code span, so that a description
        # stays, and not a type, a number or a name (`@table_plain`). The
        # row must begin its line with a pipe, so that alternatives in a
        # pattern (`a|token|b`) are no row.
        regex:
          "(?m:^)[ \\t]*\\|[ \\t]*(?:\\*\\*|__|`)?[A-Za-z0-9 _.-]{0,40}?(?:(?i:#{@words})|(?<![a-z])KEY|" <>
            @short <>
            ")(?:\\*\\*|__|`)?[ \\t]*\\|[ \\t]*(?:`(?<c>[^`\\r\\n|]+)`|(?<w>[^\\s|`]{4,}))" <>
            "[ \\t]*(?=\\|)",
        keywords: ["pass", "secret", "token", "credential", "key", "pw"],
        secret: ["c", "w"],
        require: %{"w" => "\\A.+[A-Z0-9._~+/=:!@#$%^&*-]"},
        reject: @table_plain,
        allow: :empty
      }
    ] ++ records()
  end

  # A parameter after `lead` that carries a secret: a signature, a token,
  # a key, a password, a session or a code (`?sig=`, `&X-Amz-Signature=`,
  # `?key=`, `;jsessionid=`), whose value looks like one (`@query_value`).
  # The value is what an address may hold (`@query_chars`), so whatever
  # follows it, a table's pipe, a dash or a quotation mark, stays out of
  # it and does not undo the match; a bracket inside it
  # (`?token=Zx81kQ)pLm2`) does not end it.
  defp parameter(id, lead) do
    %{
      id: id,
      regex:
        lead <>
          "(?i:sig|signature|x-amz-signature|x-amz-credential|x-amz-security-token|" <>
          "x-goog-signature|x-goog-credential|token|access_token|refresh_token|id_token|" <>
          "auth|key|api_key|apikey|api-key|secret|client_secret|password|passwd|pwd|pw|" <>
          "pass|code|session|sessionid|session_id|jsessionid|phpsessid|sid|jwt)" <>
          "=(?<w>[#{@query_chars}]*[#{@query_end}])",
      keywords: ~w(sig= signature= credential= token= auth= key= secret= password= passwd=
                   pwd= pw= pass= code= session= sessionid= session_id= sessid= sid= jwt=),
      secret: ["w"],
      allow: :empty,
      require: @query_value
    }
  end

  # A token of `length` characters over two lines, at least four of them
  # on the first.
  defp wrapped_token(length) do
    Enum.map_join(4..(length - 1), "|", fn first ->
      "[A-Za-z0-9_-]{#{first}}\\\\*[ \\t]?\\r?\\n[ \\t]*[A-Za-z0-9_-]{#{length - first}}(?![A-Za-z0-9_-])"
    end)
  end

  # Name/value records in a text that is not one whole JSON document,
  # which `Joseph.Secrets.Json` reads: in prose, in a JSON string, in a
  # text of several documents. A rule finds one member of the record, the
  # one that holds the name (`nk`, and `pn` for what it is) or, where the
  # value may come first, the one that holds the value (`vk`), and
  # `:record` says how the scanner looks for the other:
  #
  #   * `:json`: among the members after it, with any value between
  #     (`Joseph.Secrets.Members`), from `at`, where its own value begins;
  #   * `:yaml`: among the lines round it that belong to its mapping
  #     (`Joseph.Secrets.Yaml`), as `kubectl get -o yaml` prints a
  #     container's environment;
  #   * `:pair`: the rule holds both, a pair of strings
  #     (`["DB_PASSWORD", "..."]`);
  #   * `:plain`: the same for a name and a value with no quotes on one
  #     line (`name: DB_PASSWORD, value: ...`).
  #
  # `Joseph.Secrets.Json.record?/4` then says whether the name makes the
  # value a secret, as it does in a whole JSON document.
  @record_name_key "(?<![A-Za-z0-9_])(?<nk>(?i:name|key|variable|label))"
  @record_value_key "(?<![A-Za-z0-9_])(?<vk>(?i:value|val|content))"

  # What stands between a member's name and its value: the quote that
  # closes the name, which JSON may have escaped, and a colon, or the
  # arrow of a map in Elixir or Ruby.
  @record_colon "\\\\*[\"'`]?[ \\t]*(?::|=>)[ \\t]*"

  @record_name "\\\\*[\"'](?<pn>[^\"'\\\\\\r\\n]{1,80})\\\\*[\"']"

  # The comma of a pair, with any line breaks round it (written as breaks
  # by the scanner when JSON escaped them, after what is left of the
  # backslashes). White space is never given back.
  @record_comma "[\\s\\\\]*+,(?:\\s|\\\\(?!\\\\*[\"'`]))*+"

  # A name in YAML that ends its line, but for a comment, or the JSON
  # string the YAML stands in.
  @yaml_name "(?<![A-Za-z0-9_.-])(?<nk>(?i:name|key|variable|label))[ \\t]*:[ \\t]*" <>
               "(?<yq>\\\\*[\"']|)(?<pn>[^\\s\"'#,{}\\[\\]\\\\][^\"'#,{}\\[\\]\\\\\\r\\n]{0,79}?)\\k<yq>"
  @yaml_end "[ \\t\\\\]*(?:#[^\\r\\n]*)?"

  defp records do
    string = "(?:" <> @double <> "|" <> @single <> ")"

    for {form, record, regex, keywords, gate} <- [
          {"json", :json, @record_name_key <> @record_colon <> "(?<at>)" <> @record_name,
           ["val", "content"],
           "(?i:name|key|variable|label)\\\\*[\"'`]?[ \\t]*(?::|=>)[ \\t]*\\\\*[\"']"},
          {"json-value-first", :json,
           @record_value_key <> @record_colon <> "(?<at>)(?=[^\\s,}\\]])", ["val", "content"],
           "(?i:value|val|content)\\\\*[\"'`]?[ \\t]*(?::|=>)[ \\t]*[^\\s,}\\]]"},
          {"pair", :pair,
           "[\\[{][\\s\\\\]*+" <>
             @record_name <> @record_comma <> string <> "[\\s\\\\]*+[\\]}]",
           ~w(pass pw secret token credential key authori cookie session sessid sid login),
           "[\"'][\\s\\\\nrt]*+,[\\s\\\\nrt]*+[\"']"},
          {"plain", :plain,
           @record_name_key <>
             "[ \\t]*:[ \\t]*(?<pn>[A-Za-z][\\w.-]{0,79}),[ \\t]*" <>
             "(?<vk>(?i:value|val))[ \\t]*:[ \\t]*(?:" <>
             string <> "|(?<l>[^\\s\"'`,{}\\[\\]\\\\]+))", ["val"],
           ",[ \\t]*(?i:value|val)[ \\t]*:"},
          {"yaml", :yaml, @yaml_name <> @yaml_end <> "(?=[\"'\\r\\n]|\\z)", ["val", "content"],
           "(?i:value|val|content)[ \\t]*:"}
        ] do
      %{
        id: "joseph-record-#{form}",
        regex: regex,
        keywords: keywords,
        gate: gate,
        record: record,
        secret: ["q", "qt", "s", "l"],
        allow: :empty
      }
    end
  end

  @doc """
  The pattern for a record's value where the member that holds it was
  found, by how the record is written (`:json` or `:yaml`). In JSON a
  value with no quotes counts when a digit is in it, so that a variable of
  a program does not.
  """
  def record_value(:json),
    do: "(?:#{@double}|#{@single}|(?<l>(?=[^\\s,{}]*[0-9])[^\\s\"'`,{}\\[\\]()\\\\]+)(?!\\())"

  def record_value(:yaml),
    do:
      "(?<vk>(?i:value|val|content))\\\\*[\"']?[ \\t]*:[ \\t]*" <>
        "(?:(?<e>)#{@yaml_end}(?=[\\r\\n]|\\z)|#{@double}|#{@single}|#{@line})"

  @doc "The pattern for a record's name where the member that holds it was found in JSON."
  def record_name, do: @record_name

  # The named-secret pattern after `name`, which is the group `nm`.
  defp named(name) do
    "(?<nm>" <>
      name <>
      ")" <>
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
      @marker <> "(?=[\\s\"'`;,&)\\\\]|\\z)|" <> @word <> "))|" <> @empty <> ")"
  end

  # An option pattern: the option, then its value.
  defp option(option) do
    option <>
      "(?![\\w.-])(?:[ \\t]+|\\\\*[\"'][ \\t]*,[ \\t]*(?=\\\\*[\"']))(?:" <>
      @double <> "|" <> @single <> "|" <> @marker <> "(?=\\s|\\z)|(?<w>(?!-)[^\\s\"'`]+))"
  end

  # A command's password, after `flag` within sixteen arguments of the
  # command, so that each start costs a bounded amount of work. The flag
  # is matched as written, so `-p` is not `-P`.
  defp command(id, command, flag, keywords) do
    %{
      id: id,
      regex:
        "(?i:\\b(?:#{command}))(?![\\w.-])(?:[ \\t]+(?!#{flag})" <>
          @arg <> "){0,16}?[ \\t]+" <> flag <> @option_value,
      keywords: keywords,
      secret: ["q", "s", "w"]
    }
  end

  @doc "A pattern for an article, or a word like one, at the end of what stands before a name."
  def article_pattern, do: @article

  @doc """
  A pattern that matches a whole name, such as a JSON member's, that is
  a secret's: it ends in one of the words, is a capitalised name ending
  in `KEY`, is a JSON Web Token's or a bearer token's (`jwt`, `bearer`),
  or is an Authorization header's. Short names are `short_name_pattern/0`.
  """
  def name_pattern,
    do: "(?:(?i:#{@words}|(?:proxy[_-]?)?authori[sz]ation|jwt|bearer)|(?<![a-z])KEY)\\z"

  @doc """
  A pattern that matches a whole name that is a short name of a password
  (`pw`, `pwd`, `pass`, `DB_PASS`, PostgreSQL's `PGPASS`), whose value
  is a secret only when it looks like one (`plain_value/0` says what
  does not).
  """
  def short_name_pattern, do: "(?:\\A|(?<=[_.-]))(?i:pgpass|pwd|pw|pass)\\z"

  @doc """
  A pattern for a value under a short name, a short option or a
  session's name that is no secret: a number, a path, or words with space
  between them.
  """
  def plain_value, do: @plain_value

  @doc """
  A pattern for a value that is no secret where the name beside it may be
  a person's label or one word of a pair (`["Authorization",
  "Content-Type"]`): a value `plain_value/0` or a table's second cell
  leaves (`VALUE`, `required`).
  """
  def label_value, do: "(?:#{@plain_value}|#{@table_plain})"

  @doc """
  A pattern for a short word that may name a secret or something else
  (`PASS` a result, `TOKEN` a part of speech), beside which only a value
  `word_value/0` does not match is a secret.
  """
  def weak_name, do: "\\A(?i:pass|pwd|pw|token|key|credentials?)\\z"

  @doc "A pattern for a line that holds a login code and nothing else, as in a list of codes."
  def code_line, do: @code_line

  @doc """
  A pattern for a name of two parts or more, as code writes a variable's
  (`DB_PASSWORD`, `api_key`, `dbPassword`). It is no person's label and no
  word of a sentence, so beside such a secret's name every value is one.
  """
  def variable_name,
    do: "\\A(?:[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)+|[a-z][a-z0-9]*(?:[A-Z][A-Za-z0-9]*)+)\\z"

  @doc """
  A pattern for a value of one word, or of words joined as code joins
  them (`refresh`, `test_login_2`, `TestLogin`).
  """
  def word_value,
    do:
      "\\A(?:[A-Za-z]{1,15}|[a-z]+[0-9]{0,2}(?:_(?:[a-z]+[0-9]{0,2}|[0-9]{1,4}))+|" <>
        "(?:[A-Z][a-z]+)+[0-9]{0,2})\\z"

  @doc """
  A pattern for one capitalised word that tells the state of a secret, as
  a page shows it under its label (`Expired`, `Revoked`, `Required`).
  """
  def state_word,
    do:
      "\\A(?=[A-Z][a-z]+\\z)(?i:#{@table_words}|revoked|active|inactive|enabled|disabled|" <>
        "pending|set|configured|present|ok|saved|stored|copied|changed|reset)\\z"

  @doc "A pattern for a value that is itself the name of an HTTP header."
  def header_value,
    do:
      "\\A(?i:[a-z]+(?:-[a-z]+)+|accept|age|allow|authori[sz]ation|connection|cookie|date|etag|" <>
        "expires|forwarded|from|host|link|location|origin|range|referer|server|upgrade|vary|via)\\z"

  @doc """
  A pattern that matches a whole name whose value is a secret when it is
  a string that looks like one: a session's (`{"session": "..."}`) or
  this server's login code's (`{"login_code": "..."}`). An object under
  such a name is walked as any other.
  """
  def string_name_pattern,
    do:
      "\\A(?i:session|sessionid|session_id|sessid|sid|jsessionid|phpsessid|" <>
        "login[_-]?code)\\z"

  @doc """
  A pattern that matches a whole name under which every string is a
  cookie (`cookie`, `cookies`, `set-cookie`).
  """
  def cookie_name_pattern, do: "\\A(?i:(?:set-)?cookies?)\\z"

  @doc """
  A pattern for a session's value that looks like a token: eight
  characters or more with no space, a letter and a digit, and not a UUID,
  which names a session the server knows, such as a task's.
  """
  def token_value,
    do:
      "\\A(?![0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\z)" <>
        "(?=[^0-9]*[0-9])(?=[^A-Za-z]*[A-Za-z])\\S{8,}\\z"

  @doc """
  A pattern that matches a whole argument that is a long option taking a
  secret (`--token`, `--password`), whose value is the next argument. One
  that turns the secret off (`--no-token`, `--skip-password`) and one with
  a single dash (`-token`) are not.
  """
  def option_pattern, do: "\\A--#{@option_off}(?i:[a-z0-9_-]*(?:#{@option_words}))\\z"

  @doc """
  A pattern that matches a whole argument that is a short option for a
  password (`--pass`, `--pw`, `-p`), whose value is masked only when it
  looks like a secret.
  """
  def short_option_pattern, do: "\\A(?:--(?i:#{@short_option_words})|-p)\\z"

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

  @doc """
  A pattern that matches a whole login code of the shape the server makes
  (`Joseph.Auth`), in any case and with its dash or without: one that
  cannot be taken for a ticket's key, a range, a time or a size, so the
  rules find every code that is printed.
  """
  def login_code_pattern, do: @code_shape

  @doc """
  Values a rule with `allow: :empty` leaves alone, whole and in any case,
  with dots or an ellipsis for a value left out (`...`, `…`), also before
  the backslashes of an escape, or where the quotes round it end the value
  and the rest of the line is taken with it (`"DB_PASSWORD: ...", "PORT":
  "80"`).
  """
  def empty_values,
    do:
      "\\A(?i:|null|nil|none|true|false|(?:\\.{2,}|(?:\u2026)+)" <>
        "(?:\\\\+|\\\\*[\"'`](?=[\\s,;:)\\]}]|\\z)[\\s\\S]*)?|\\[redacted\\]|" <>
        "\\[private key redacted\\])\\z"
end
