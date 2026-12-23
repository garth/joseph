# Secret masking

How secrets are found in text and replaced, and how to add a rule.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The masking was planned and reviewed in [history-masking-plan.md](../history-masking-plan.md).

## Secrets: `Joseph.Secrets`

### The rules

`Joseph.Secrets`: finds secrets in text and replaces them with `[redacted]` (`[private key redacted]` for a key).
The rules are gitleaks' default set, vendored at v8.30.1 in `priv/secrets/` (MIT: `gitleaks.toml` and `LICENSE.gitleaks` as fetched, and `gitleaks.json`, which `dev/secrets/update.sh` makes from the TOML with Python's `tomllib`; a test checks the SHA-256 the JSON records against the TOML; GitHub secret scanning skips `priv/secrets/**` and `test/**` through `.github/secret_scanning.yml`, because gitleaks' own allowlist holds public example keys that GitHub flags as Google API keys, so keep that file when updating the rules), and Joseph's own in `Joseph.Secrets.Rules`, which have no entropy threshold: a name that ends in a secret's word (`password`, `passphrase`, `secret`, `token`, `credentials`, `api_key` and the other kinds of key, or capitals ending in `KEY`, hyphens and dots included) with its value in prose, shell, YAML (the block under it, or the next line) and JSON at any depth of escaping; long options such as `--password`; Authorization headers, whose whole value goes when the scheme is not one it knows; Bearer and Basic credentials; passwords in addresses; and private keys with or without their END line.
No pattern matches the run of name characters before the word, so a long dotted name costs nothing.

### The rule set, the scanner and JSON

`Joseph.Secrets.RuleSet` compiles them once into `:persistent_term`: it leaves out the five rules scoped to file paths, removes the lazy `[\w.-]{0,50}?` prefix from 101 gitleaks patterns (PCRE retries it at every position; the capture groups stay the same, and an allowlist that reads the whole match gets the name back) and builds the keyword prefilter, one `:binary.matches/2` pass over the casefolded text that also counts a keyword inside another one found and looks for the few that can overlap one.
`Joseph.Secrets.Scanner` applies gitleaks rules as gitleaks' detector does (secret group, entropy, global and rule allowlists and stopwords) and adds Joseph's findings, which no allowlist cancels; it reads JSON's escaped `\n`, `\r` and `\t` as line breaks without moving a byte, and merges findings that overlap or touch.
An allowlist that reads the whole line runs once for each line, rule and list, however many matches the line holds (a memo in `findings/2`), so k candidates on a line of n bytes no longer cost k × n.
A text that is one whole JSON object or array is decoded with Jason (`Joseph.Secrets.Json`, member order kept, JSON inside its strings three levels down): the value under a secret's name goes whole, so does the `value` beside a `name` or `key` that names one (and, beside a short name such as `DB_PASS`, a `value` that looks like a secret), an Authorization header keeps a scheme it knows, and the document is printed again only if something changed, pretty only if it was.
There is no JSON parser of its own, and an item after a secret's name in an array is not taken as its value.

### Bounds and the version

Every scan is bounded and fails closed: a text over 1 MB is not scanned, every pattern runs with a PCRE match limit, and `mask/2` scans in a process of its own with a deadline (a second unless `:timeout` says otherwise) and a heap limit; on any of these `masked/2` gives a `[withheld: ...]` placeholder and `secret?/2` says yes.
`version/0` is a hash of `RuleSet.fingerprint/2`: the gitleaks JSON, the rule definitions, the source of `rules.ex`, `rule_set.ex`, `rule.ex`, `scanner.ex`, `json.ex` and `secrets.ex` (`RuleSet.sources/0`, so every pattern, limit and piece of logic), and the versions of PCRE, the Unicode tables and Jason, so no number needs bumping by hand.

### What the loader and Joseph's own rules add

The loader replaces the ending 150 gitleaks patterns put after a token (a quote, white space, `;` or the end) with `(?![A-Za-z0-9_-])`, so a token before a full stop, a bracket, `**`, a colon or the rest of an address is found; `generic-api-key` is widened less, since its value takes `.` and `=`: it also takes a value before `,`, `)`, `]`, `>` or `*` and after `<`, `[`, `(` or `*`, never before `(`.
The scanner runs the rules over the text as written and, when it has Markdown's underscores round a word, again with those underscores read as spaces (`unemphasise/1`, bytes kept in place, `views/2`), so `_sk-ant-..._` is found and so is a Google API key whose last character is `_`, which the second view alone cut short.
Joseph's rules also take Markdown round a name (`**Password**:`) and a `### Password` heading with the value on the next line, `API key` with a space, Unicode spaces (zero-width joiners too) and full-width colons and equals signs, `pw`, `pwd` and `pass` (`@short`: not "tests pass:", Go's `--- PASS:` or `PWD` in capitals alone, the working directory) in a rule of their own (`joseph-short-secret`) whose value must look like a secret (`@plain_value` rejects a count, a path or a word followed by more words), `user: bob pass: x`, `secret_key_base`, `licence_key`, Anthropic `sk-ant-` keys and OAuth tokens and Tailscale `tskey-` keys of any length, `Cookie:` and `Set-Cookie:` (not one that begins with an attribute such as `SameSite=`, nor one with no value of six characters; a quoted value goes too), a token as an address's user, this server's own login link (`/login/link/<token>`, `joseph-login-link`) and the code `joseph login` prints with it (two groups of four within four lines after "login", `joseph-login-code`), query secrets (`?sig=`, `?key=`, `?code=`, `?session=`, `;jsessionid=`, the `X-Amz-` signatures) whose value looks like one and does not end in prose's punctuation, so a Markdown link's closing bracket stays out (`@query_value`; a named-secret match that is a query parameter is left to that rule, `query: :skip`), the passwords of `mysql -pX`, `sshpass -p X`, `docker login -p X`, `redis-cli -a X`, `mongosh -p X`, `7z -pX`, `zip -P X`, `ldapsearch -w X`, `openssl -pass pass:X`, `smbclient -U user%X` and `curl -b name=value` (`command/4`; sixteen arguments at most, so each start is bounded; escaped quotes too), and a Markdown table row that begins its line with a secret's name in its first cell, not a type, a number or a capitalised name (`@table_plain`).
After an article, a value of plain words with a word no password is made of is prose ("Fix the token: refresh on expiry", `:prose`).
A rule may have `:require` (one pattern or one per group), `:reject`, `:prose` and `:query`.
JSON also takes `pw`, `pwd` and `pass` as names (a string that looks like a secret), `jwt` and `bearer`, a string under `session` or `sid` that looks like a token and is not a UUID, everything under `cookie` or `cookies` but a cookie's attributes, the item after `--token` and the like in an array (not `-token`, nor an option that turns the secret off, `--no-token`, `--skip-password` and the others of `@option_off`, as in text), and after `--pass` or `-p` one that looks like a secret.
The walk keeps what it worked out from each name and string for the rest of the document, in the scanning process's dictionary, so a large repetitive document scans in well under a second.
`mask_data/2`'s own wrapping takes none of the three levels of JSON, so a string in its data is masked as `masked/2` masks it alone.

### Tests, and adding a rule

`test/support/fixtures/secrets/` holds the corpus (`leaks.txt`, shapes that must be masked, tried in JSON and prose too; `ordinary.txt`, ordinary text that must come through unchanged), run by `test/joseph/secrets_corpus_test.exs`.
`mask_data/2` masks a map or list as one JSON document and `masked_strings/2` masks each string of a term of the server's own.
Add a rule in `Joseph.Secrets.Rules` with tests in `test/joseph/secrets_test.exs` on the text as it is, in JSON once and twice and inside prose, and keep `test/joseph/secrets_bounds_test.exs`, which times the worst inputs, passing; a new gitleaks tag goes through `dev/secrets/update.sh`.
Masking a masked text leaves an ordinary text as it is, but in a contrived one a marker can change how another rule reads the line, so nothing relies on that.
