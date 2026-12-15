# Masking secrets in Joseph's history: plan

*Status, 14 December 2026: built and merged (PRs #137, #142 and #172). This is the record of the plan and of the review that followed, kept as it was written. Since then the list of conversations has become the history overlay (PR #182): where this note says "the History page" or `/history`, read the overlay for the list and the search, and the reader at `/history/<number>` for one conversation. `Joseph.Secrets` and `Joseph.History.Masks` hold what the code does now.*

Garth approved this plan on 13 December 2026 with every recommendation below. It is built in two pull requests: #137 (the scanner, branch `history-masking-redesign`) and #142, stacked on it (the masked copies, branch `history-masking-redesign-2`). Notes marked "As built" say where the build differs from the proposal. A security review of master at `95bfcb2`, on 13 December 2026, found nine defects; section 11 says how each was settled, and notes marked "After the review" say what changed in each section.

## Where we are

Joseph reads its earlier conversations with `list_conversations`, `read_conversation` and `search_conversations` (`Joseph.History`, `Joseph.MCP.HistoryTools`). Secrets are taken out when Joseph reads, by `Joseph.Transcript.Redact`: 936 lines with a JSON parser of its own and a text scanner. Four Codex reviews (three on PR #111, one after it merged, on master at `fd6d436`) each found ways past it. The last one found five high-severity leaks: structural masking lost after a JSON parse fails part-way, YAML block scalars with a trailing comment, unlisted Authorization schemes keeping the credential, values that carry on after a marker, and hyphenated names such as `X-SIGNING-KEY` (with secret-looking member names). It also found superlinear time on dotted names (60.6 ms for 2,600 bytes), output that grows under nested encoding, and ordinary report items masked whole. `Memory.write`, the widget checks, `read_task_log` and the terminal screen use the same function.

Garth chose to mask once, when an event is written, with an established rule set, and to store the masked copy for agents to read.

## The design in brief

1. A new scanner, `Joseph.Secrets`, built on the gitleaks rules (MIT, vendored at v8.30.1) plus a short list of Joseph's own rules for named secrets, Authorization headers, addresses with passwords, private keys and YAML blocks. Every pattern runs through Erlang's `:re` with a match limit, behind a keyword prefilter, inside a size cap and a deadline. Any failure withholds the text.
2. A new table, `event_masks`, holds a masked copy of each event of Joseph's conversations that an agent can read. The event log is not changed: `events` keeps the raw text for the web app.
3. A masker process writes the copy as soon as the event commits, and a sweep at boot fills in what is missing or was made by older rules (the backfill).
4. The history tools read and search only `event_masks`. An event with no current copy reads as a placeholder and is never searched.
5. Everything else that calls `Joseph.Transcript.redact/1` moves to `Joseph.Secrets`, and `Joseph.Transcript.Redact` is deleted.

## 1. Where masking happens

### What gets a masked copy

Only events in Joseph's own sessions (kind `coordinator`), because only those are read back through the history tools. Each masked copy is an allow-list projection of the payload: a field not named below is not copied, so a field added to a payload later stays out of agent reads until someone adds it here.

| Event | Fields copied, every string masked | Kind stored |
|---|---|---|
| `input_queued` from `user`, typed | `text` (the text, or `body` when there is no `text`), `attachments` (names only) | `user` |
| `input_queued` from `user`, a reaction | `reaction` (`message`, `emoji`, `label`) | `reaction` |
| `input_queued` from any other sender | `body`, and the sender (a schedule's id is free text) | `report` |
| `user_notified` | `message`, `reactions` (emoji and label), `projects` | `joseph` |
| `reacted_to_user` | `message` (a number), `emoji` | `joseph_reaction` |
| `compact_failed` | `reason`, `message` | `compact_failed` |

Task reports and outcomes reach Joseph as `input_queued` reports, so they are covered. Tool output is not stored by the server (the harness keeps it), so `read_task_log` and the screen keep masking when they read, with the same scanner (section 7). Memory files and widget text are refused at write time if they hold a secret, as now, with the same scanner. Workers' own sessions get no copies.

After the review: this paragraph used to say that no tool reads workers' events back. `get_task` does, for Joseph and `ops`, and gave them as stored, so a later conversation could read a brief or a report with its secrets. It now masks each event it gives when it reads it, with the current rules (section 7). A worker's log needs no masked copies: nothing searches it in bulk, and `get_task` reads 100 events at most.

### Storage

```
event_masks
  session_id   binary_id  primary key part
  seq          integer    primary key part
  version      string     the rule set's version (a hash of the rules and the projection)
  kind         string     user | reaction | report | joseph | joseph_reaction | compact_failed
  payload      map        the masked projection above
  sender       string     the masked sender
  folded       text       the casefolded masked text, for messages (user and joseph) only
  withheld     string     null, or too_large | timeout | error when a field was withheld
  inserted_at
```

A separate table, not new columns on `events`: the log stays append-only and untouched, the masks are derived data that can be dropped and rebuilt from the log at any time (reads fail closed meanwhile), and no other query in the app loads them.

### Raw and masked

I recommend keeping both. The raw payload stays in `events`, as the source of truth it already is: the dashboard, the session pages and `/history` show it to Garth as today. Agents get only `event_masks`: no MCP tool returns the raw text of Joseph's conversations (`read_task_log` already refuses sessions of kind `coordinator`). The raw copy is protected by the web login and the database file's mode (0600, the service's user). It is not protected from workers: they run as the same user with a shell and could open the database. Masking keeps secrets out of what the history tools give Joseph. It does not make the database safe from a worker that goes looking, and that was true before.

### Who writes the copy, and when

The masker (`Joseph.History.Masker`) subscribes to every session's events (`Joseph.Sessions.subscribe_all/0`). When an event of Joseph's of a masked type commits, it masks it in a task with a deadline and upserts the row. Normally the copy exists within milliseconds of the write.

I am not doing it inside the session server's transaction. Scanning there would hold SQLite's write lock while it runs (other writers wait, and the busy timeout is two seconds), a scanner fault could crash Joseph's session process, and the last review already flagged masking work in that process as delaying a reset. The masker also needs no change to `Joseph.Sessions.Server` at all. The cost is a window of a few milliseconds in which the newest message reads as "not yet checked". If you would rather have the copy written by the call that writes the event, the masking can run in the writer after the commit; it is the same function either way.

## 2. The scanner, `Joseph.Secrets`

### Rule source

The gitleaks default configuration, `config/gitleaks.toml` at tag v8.30.1 (21 March 2026; the rule ids are the same on master at 5f6ec56). It is MIT licensed (copyright 2019 Zachary Rice), so it can be vendored with its licence beside it. Joseph's own licence (PolyForm Noncommercial) does not conflict. Files:

- `priv/secrets/gitleaks.toml`, verbatim, and `priv/secrets/LICENSE.gitleaks`
- `priv/secrets/gitleaks.json`, generated from the TOML and committed, with the source tag and its SHA-256
- `dev/secrets/update.sh`, which fetches a tag and regenerates the JSON with Python's `tomllib`, so the app needs no TOML library and no new Mix dependency (the Nix deps hash stays as it is). A test checks that the JSON's recorded SHA-256 is the TOML's.

Of the 222 rules, one (`pkcs12-file`) is a file path with no pattern, and four more apply only to certain paths (`freemius-secret-key`, `hashicorp-tf-password`, `kubernetes-secret-yaml`, `nuget-config-password`). A message has no path, so those five are left out and 217 rules remain. All 221 patterns and every allowlist pattern compile under `:re` (PCRE2, OTP 29) as written: Go's RE2 has no lookarounds or backreferences, so gitleaks patterns use nothing PCRE lacks. `\w` stays ASCII, as in Go (no `:ucp`).

### Loading and running

The JSON is read and compiled once at first use and kept in `:persistent_term` (a compiled regex cannot be a module attribute on OTP 28 and later). Gitleaks' detector logic is reproduced as v8.30.1's `detect.go` applies it:

- Keyword prefilter: every rule has keywords; one `:binary.matches/2` over the lowercased text with all keywords compiled together (Aho-Corasick) says which rules can match, and only those run.
- The secret is the rule's `secretGroup`, or the first non-empty capture group, or the whole match.
- Entropy: Shannon entropy of the secret, which must be above the rule's `entropy`.
- Allowlists, global and per rule: regexes against the secret, the match or the line (`regexTarget`), stopwords against the secret, with the OR and AND conditions.

Two changes at load time. First, 101 rules begin with `[\w.-]{0,50}?` (five of them twice). It is a lazy optional prefix that only widens the match to take in the name before a keyword. RE2 runs it in linear time, but in PCRE every start position retries it up to 50 times, or 2,500 for the doubled ones. That is what made the review's dotted-name text slow. The loader removes it. The capture groups are unchanged (the rest of the pattern does not depend on the prefix), so the secret found is the same; only the match starts later. Where an allowlist targets the match, the loader puts the name back by stepping back over up to 50 characters of `[\w.-]` before matching it.

Second, after the review: 150 of the rules in use end the token with `(?:[\x60'"\s;]|\\[nr]|$)`, so a backtick, a quote, white space, a semicolon or the end of the text had to follow it. That holds in source code. In a message a token is as often followed by a full stop, a comma, a bracket, Markdown's `**`, a colon or the rest of an address, and the Anthropic, OpenAI, JWT, Stripe, Google, npm and Hugging Face tokens all came through in those places. The loader now replaces that ending with `(?![A-Za-z0-9_-])`: no letter, digit, `_` or `-` may follow, so a token still cannot be the start of a longer one. Over 302,479 lines of this repository's code and docs and its dependencies' sources, the new ending matched nothing the old one did not. The generic rule (`generic-api-key`) keeps a narrower ending, because its value takes `.` and `=`: widened the same way, it matched 538 more lines of that code before its entropy and allowlist checks. Its names that Joseph's rules do not know (`auth`, `creds`, `access`, `app_key`, `client_key`, `ssh_key` and the like) then leaked before a comma or a bracket, so after the review of PR #172 it also takes a value followed by `,`, `)`, `]`, `>` or `*`, and one opened by `<`, `[`, `(` or `*`, but never one followed by `(`, which is a call in code. Over 536,853 lines of this repository and its dependencies that matched nothing more.

Gitleaks also decodes base64, hex and percent-encoded runs and scans them again. I am leaving that out for now (section 8).

### Joseph's own rules

Gitleaks is tuned to find secrets in code with few false alarms, so it misses things a person types in a chat: its generic rule wants a value of ten or more characters with entropy above 3.5, so `password: hunter2` passes, and it has no rule for Authorization headers or passwords in addresses. Joseph's rules live in Elixir (`Joseph.Secrets.Rules`) in the same shape as a gitleaks rule (pattern, secret group, keywords, entropy, allowlist), go through the same loader, and have no entropy threshold. Their findings are added to gitleaks'; a gitleaks allowlist never cancels one of Joseph's.

- Named secret. A name that ends in `password`, `passwd`, `passphrase`, `secret`, `token`, `credential` or `credentials`, `api key` or `apikey`, `private key`, `secret key`, `signing key`, `access key`, `encryption key` or `master key` (any case, with `_`, `-` or `.` between words), or a capitalised name that ends in `KEY`. "Ends" means the next character is not a letter, digit, `_`, `.` or `-`, so `tokens`, `max_tokens` and `token_url` are not names of secrets, and `X-SIGNING-KEY`, `db.password`, `AWS_SECRET_ACCESS_KEY` and `x-api-key` are. The pattern matches only the end word and what follows it, never the run of name characters before it, so a long dotted name costs nothing (the cause of the old superlinear time). Then optional quotes and backslashes, an operator (`=`, `:`, `:=`, `=>`, `?=`), and the value:
  - quoted (after any number of backslashes): up to the same quote with the same number of backslashes before it, across lines if need be, or to the end of the text if it never closes;
  - starting with `{` or `[`: the rest of the line;
  - unquoted after `:` or a spaced `=`: the rest of the line;
  - unquoted after a bare `=`, as a shell writes it: up to white space, a quote, `;`, `,`, `&`, `)` or an escaped newline;
  - nothing on the line: a YAML block (`|` or `>` with any modifiers, and an optional trailing comment) takes every line indented under it; otherwise the next line that is not blank, unless it names something of its own (`PORT=4000`, `port: 1`).
  The values allowed through are only an empty value, `null`, `nil`, `none`, `true`, `false` and `[redacted]`. A `$NAME` reference is masked like any value, since a hash or a password can start with `$`.
- Long options: `--password`, `--token`, `--secret`, `--api-key` and the like followed by a space and a value.
- Authorization and Proxy-Authorization, in any case and with `_` or `-`, as a header, a JSON member or an argument: after a known scheme (`Basic`, `Bearer`, `Token`, `Digest` and the others the current redactor lists) everything up to the end of the line or the closing quote; with an unknown scheme, the whole value, scheme included. A value on the next line is taken as for a named secret.
- `Bearer` or `Basic` followed by a credential anywhere (eight or more token characters, with a digit or one of `._~+/=-`, so "the bearer of" and "basic understanding" stay).
- A password in an address: `scheme://user:password@host`.
- A private key: `-----BEGIN … PRIVATE KEY-----` to its END line, or to the end of the text when there is none (gitleaks' own rule needs the END line).

After the review, these were added:

- Tokens gitleaks has no rule for: every `sk-ant-` key and OAuth token (Claude Code's `sk-ant-oat01-` and `sk-ant-ort01-`, and API keys of any length), and Tailscale keys (`tskey-auth-`, `tskey-api-` and the other kinds). Both are in use on this host.
- Markdown round a secret's name: `**Password**:`, `*password*:`, `_password_:`, `**Password:** x` (the value keeps its space), and `API key` written with a space. The other two-word names still need `_`, `-` or `.`, so that "A private key: ..." in prose stays.
- Unicode round the operator: no-break, thin, ideographic and zero-width spaces, a full-width colon (`：`) and a full-width equals sign.
- Short names: `pw` and `pwd` as a whole word or after a separator; `pass` after a separator (`DB_PASS`), before a bare `=` (`PASS=x`), in quotes (`"pass":`) or first on its line (`pass: x`), but not in a sentence ("tests pass: all green") or in Go's test output (`--- PASS: TestName`). `secret_key_base` and `license_key` or `licence_key` are names too. After the review of PR #172 the short names are a rule of their own whose value must look like a secret: one that begins with a number or a path, or a word of letters followed by more words, is left (`PASS: test/x_test.exs`, `Pass: 2314`, `pass=2314 fail=0`, `pwd: /home/garth`, `* pass: lint, format, tests`), and `PWD` in capitals alone is the shell's working directory, not a name.
- `Cookie:` and `Set-Cookie:` headers: everything from the first `name=value`, and `--cookie` as an option.
- A token as the user of an address with no password (`https://<token>@github.com/...`): sixteen characters or more with a letter and a digit, so `git@` and a name stay.
- Query parameters that carry a secret: `sig`, `signature`, the `X-Amz-` and `X-Goog-` signatures and credentials, `token`, `access_token`, `key`, `api_key`, `secret`, `client_secret`, `password`, `pwd` and the like.
- `mysql -pX` (and its kin and MariaDB's), where the password follows `-p` with no space, and `sshpass -p X`, within sixteen arguments of the command so that each start costs a bounded amount of work. As built since, the same rule covers eleven commands: `mysql -pX`, `sshpass -p X`, `docker login -p X`, `redis-cli -a X`, `mongosh -p X`, `7z -pX`, `zip -P X`, `ldapsearch -w X`, `openssl -pass pass:X`, `smbclient -U user%X` and `curl -b name=value`.
- A Markdown table row that begins its line, whose first cell names a secret and whose second holds one word with a digit, a symbol or a capital after its first character, or a code span, so that a description or a type (`string`) stays.

### JSON

A text that is one whole JSON document (a task's report always is) is decoded with Jason, keeping member order (`objects: :ordered_objects`). Then:

- the value of a member whose name is a secret's name (whole name, by the rule above) is replaced whole, whatever it is, except an empty string, `null`, `true`, `false`, `[]` and `{}`;
- in an object whose `name` or `key` is a secret's name, the `value` member is replaced;
- every other string, member names included, is scanned as text; a string that is itself a whole JSON document is decoded in turn, up to three levels;
- after the review: a string under `pw`, `pwd` or `pass` (whole, or after a separator) is replaced as any secret's name is; a string under a cookie's or a session's name (`cookie`, `set-cookie`, `session`, `sessionid`, `sid`) is replaced, while an object there is walked; and in an array, the string after a long option that takes a secret (`["--token", "x"]`) is replaced, as an argument list;
- after the review of PR #172: under a short name only a string that looks like a secret goes (`{"pass": 2314}` and `{"pwd": "/home/garth"}` stay); under a session's name only a token (eight characters or more, a letter and a digit, no space, not a UUID, so `{"session": "<uuid>"}` stays); under `cookie`, `cookies` or `set-cookie` a string with `=` or that looks like a token, and in a cookie jar every string but a cookie's attributes (`{"cookies": [{"name": "sid", "value": "x"}]}`); `jwt` and `bearer` are names; a negated option (`--no-token`) or one with a single dash (`-token`) takes no value, and after `--pass` or `-p` only a value that looks like a secret goes (`["--pass", "2"]`, `["-p", "8080:80"]` stay). `mask_data/2`'s own wrapping takes none of the three levels;
- the document is encoded again (pretty if the original held a newline) only if something changed; otherwise the original text is kept byte for byte.

There is no fragment parser. A text that is not one whole document is scanned as text, and the text rules accept quotes and backslashes round names and values, so `{"password": "x"}` and `\"password\": \"x\"` inside a log line are still caught. The current "item after a secret's name in an array" rule goes: it is what masked the whole build-and-restore result after "Rotated the database password". `["Authorization", "Basic …"]` is still caught by the Basic rule.

### Replacement

Every finding's span is replaced by `[redacted]` (`[private key redacted]` for a key); overlapping spans are merged first. A text grows by at most the length of a marker for each finding. In a JSON document encoded again, a replaced number gains two quotes, which nesting escapes again; the three-level cap keeps that to a few bytes a finding, so the eight-level growth from 1,031 to 1,552 bytes cannot happen (deeper strings are scanned as text and not re-encoded). As built, masking a masked text again leaves an ordinary text as it is, but random tests found contrived texts where one rule's marker changes how another reads the line, so nothing relies on it.

## 3. Bounds

- Size: a string over 1 MB is not scanned and is withheld for agents.
- Match limit: every `:re.run` gets `match_limit` (calibrated in tests so the worst inputs below pass with room to spare) and `:report_errors`; `{:error, :match_limit}` withholds the string.
- Deadline: the scan runs in a task with a time limit (5 s in the masker; 1 s for read-time uses). On timeout the task is killed and the string is withheld.
- Withheld means the agent sees `[withheld: could not be checked for secrets]` or `[withheld: too long to check for secrets (N characters)]`, and `withheld` is set on the row. Raw text never passes.

Measured with a prototype of the gitleaks part (217 rules, keyword prefilter, prefix removed) on this machine:

| Input | Gitleaks rules, as written | After the change |
|---|---|---|
| The review's dotted names, 680 / 2,600 / 10,280 bytes | 2.9 / 12.3 / 57 ms | 0.06 / 0.19 / 0.72 ms |
| 133 KB of random base64 | 623 ms | 8.6 ms |
| 122 KB of prose dense with keywords | | 34 ms |
| `key=` repeated to 100 KB (worst case for the generic rule) | | 145 ms |

The current redactor took 3.9, 15.4 and 60.6 ms on the dotted-name inputs of 680, 1,320 and 2,600 bytes. Joseph's rules come on top; each is written so that a start position does a bounded amount of work, and the tests hold the whole scanner to a time per kilobyte on these inputs and on adversarial ones (long runs of quotes, backslashes, brackets, `token=` and dotted names).

## 4. Backfill and rule changes

The migration (`20261229090000_create_event_masks.exs`; as built, since #136 took `20261227090000`) only creates the table. The masker's sweep does the rest: at boot, and once an hour as a safety net, it walks Joseph's conversations newest first and, in each, the events of masked types newest first, 200 at a time, that have no row or a row from another `version`. It masks them outside any transaction and upserts each batch in a short one. Newest first means the conversation before the current one, which Joseph is told to read at the start, is done within the first second. The service database is 21 MB in all, so the whole backfill should take seconds.

A change to the rules or the projection changes `version`, so the next boot re-masks everything the same way.

After the review: the version used to cover the gitleaks JSON, the six rule definitions and a number bumped by hand (`@logic`). A change to the scanner, the JSON walk, the patterns compiled from `Joseph.Secrets.Rules` outside the definitions, or a limit such as the match limit or the levels of JSON, would have left every old copy read as current unless someone remembered the number. The version is now a hash of the gitleaks JSON, the definitions, the source of every module that decides what is masked (`rules.ex`, `rule_set.ex`, `rule.ex`, `scanner.ex`, `json.ex` and `secrets.ex`), and the versions of PCRE, the Unicode tables and Jason (`Joseph.Secrets.RuleSet.fingerprint/2`). The projection's part is a hash of `masks.ex`, which replaced `@projection`. So any change to that code re-masks the history on the next boot, even a comment; a re-mask of 5,000 events took 4.3 seconds in a test, and reads fail closed meanwhile.

After the review, the sweep and the masker also hold up when something fails:

- An event whose copy cannot be made (its payload is not what the projection expects) gets a copy that withholds everything, marked `error`, instead of raising and ending the sweep.
- A batch the database refuses is written again one row at a time, so one bad row costs only itself; after three refusals in a row the rest are given up as failed, since the database itself is the trouble then.
- A step of a sweep that raises is tried again after 1, 2 and 4 seconds, and then the sweep passes over the rest of that conversation and goes on with the older ones. A sweep that passed anything over, or left a copy unwritten, is incomplete: `Masker.sync/1` says `{:error, :incomplete}`, and the next sweep starts after a minute instead of an hour.
- A live copy that could not be written is tried again after 1, 5 and 30 seconds and 2 and 10 minutes, and then left to the sweep.
- A copy withheld because its scan ran out of time, or failed, is not current for ever: the sweep makes it again (`Masks.retried/0`), and a live one is tried again on the same pauses. A text too large or past the match limit is withheld again on every try, so it is not. After the review of PR #172 such a copy counts its tries (`timeout`, `timeout:2` and so on) and is made at most eight times under one version (`Masks.max_tries/0`: the first, five live retries and two sweeps), so a text that always runs out of time costs that once and not five seconds in every sweep. The JSON walk also keeps what it worked out from a name or a string for the rest of the document, which took the review's 1 MB JSON documents from 5.6 to 9 seconds (withheld every time) down to under a second.
- After the review of PR #172 there is one sweep timer at most: a sweep asked for sooner replaces the one waiting, and a replaced timer's message is ignored. Before, each live copy given up on added a chain of sweeps for good. A conversation with nothing left to mask is a step of its own, so a step that raises is always at the conversation it could not read, and that is the one passed over.

Until an event has a row of the current version, agent reads fail closed: its text reads `[not yet checked for secrets]`, its other fields are left out, and search does not see it. I recommend this strict check over serving a copy made by older rules while the sweep catches up, because a rule change is most often a fix for something the old rules missed.

## 5. Agent reads

`History.read/2` and the window code keep their shape. The events of a window are swapped for their masked copies (`payload` and `sender` from `event_masks`) before `entries/2` builds the entries, and reactions are read from the masked copies of the reaction events. Cutting and the 24,000-character budget work on the masked text, as now. `Transcript.present/2` and `field/1` stop masking in History, because the text is masked already. A conversation's `masked_title` comes from the masked copy of its first message. Message counts, compaction counts and endings stay as they are: they read only types, senders and numbers, never text.

## 6. Search

Search for agents reads only `event_masks`. `folded` is `fold/1` of the masked text, so a word matches exactly when `instr(folded, fold(word)) > 0` for every word. That is the same test `hit/3` makes in Elixir now, done in SQL, so a page of rows returns only hits and nothing has to be decoded to be checked. Everything that guards the raw-text prefilter goes: the `LIKE` patterns, the ASCII-only and backslash checks and the marker-overlap test. The stored memory note about raw `LIKE` no longer applies, since no raw text is read. What stays the same: newest first by conversation and then `seq`, the 50,000-event budget counted by `seq` as now, `complete`, `unsearched`, `misplaced`, `until:`, eight words at most and full case folding. The misplaced check reads the masked copies too. As built, counting its reads in `scanned` is left to PR #131, which reworks that check. Snippets are cut from the masked text.

I recommend the History page search the masked copy too, so there is one search. A word that is only inside a secret then finds nothing on the page either. The results still show the raw message, as the page does everywhere. The alternative is to keep the page's raw search, which keeps the prefilter code that this change otherwise deletes.

## 7. Other users of `redact/1`

| Caller | Now | After |
|---|---|---|
| `Memory.write` (`check_content/2`) | refuses what `redact/1` changes | refuses when `Joseph.Secrets` finds anything or cannot finish |
| `Widgets` (spec and notes) and `Widgets.Requests` (reason) | the same | the same, with the new scanner |
| `Widgets.Stale` (notes in a report) | masks | masks |
| `read_task_log` entries (`Transcript.present/2`) and the screen (`Tasks`) | masks at read time | masks at read time with the new scanner, withheld on failure |
| `Copilot.Catalogue` (an error it logs) | masks | masks |

After the review, these read event or conversation text too, and now mask it:

| Caller | Before | After |
|---|---|---|
| `get_task`'s events (Joseph, `ops`) | as stored | each event's payload, sender and device masked as one JSON document when read (`Joseph.Secrets.mask_data/2`), side by side within five seconds in all; one not masked in time keeps only its number, type and time. 100 events at most. |
| The task in `list_tasks`, `get_task` and `start_task`, the task in `read_task_log`'s answer, and `list_artefacts` | as stored | every string masked (`Joseph.Secrets.masked_strings/2`): a task's name is Joseph's own words, and an artefact's summary the task's |
| The screen in `task_blocked` and `task_stalled` reports, and the message of a `task_blocked` | shortened only | masked, then shortened, before the event is written and the report sent |
| The dictation checker's recent messages, posted to `JOSEPH_LLM_URL` | raw, cut to 200 characters | read from the masked copies, then cut; a message with no current copy is left out |
| Push notification bodies | the first 300 characters as written | masked, then cut to 300 characters; a message that cannot be checked within two seconds goes out as "New message from Joseph". A permission request's task name and tool name are masked too. |
| After the review of PR #172: the worker's last message and the earlier one in a `stopped_without_report` report, and the error message in a `turn_failed` one | shortened only | masked, then shortened, before the event is written and the report sent |
| The input `start_task` and `send_to_task` give back | as stored | its body masked: a call with an earlier input's idempotency key (which `get_task` lists) is given that input |
| The event `react_to_user` gives back | as stored | the quote of the user's message masked |
| A schedule's prompt in `list_schedules` and the other schedule tools | as written | masked; nothing refuses a secret in a schedule's file |

`get_task` masks the events as it reads them and keeps no copies of workers' events, as `read_task_log` already did with a task's log. A copy pays for itself where a search has to read 50,000 events and match them in SQL. `get_task` reads 100 events at most and searches nothing, so masking as it reads costs little and always uses the current rules, and the bulk of the database needs no second copy and no backfill after each rule change.

`Joseph.Transcript.redact/1` goes and the callers call `Joseph.Secrets` directly. There is one scanner and one rule set, so a write is refused exactly when masking would change it. As built, the text a memory change brings is checked before `while_open/2`, in the caller, and the whole file once more inside Joseph's session process, where a file is 16 KB at most (the review's point about delaying a reset). The memory and widget tests and their wording will change with the rules: some texts refused now will pass, and some will be refused that pass now.

## 8. What it guarantees and what it does not

For agent reads through the history tools:

- No raw text of Joseph's conversations reaches an agent through these tools. Every string comes from a masked copy made by the current rules; anything else reads as a placeholder and is not searched.
- After the review, the same holds for the other tools of Joseph's: `test/joseph/mcp/no_raw_text_test.exs` puts secrets in a conversation and in a task (the brief, its name, a progress note, its log, its screen, a prompt it waited at, its report and an artefact's summary), resets, calls every tool Joseph has, and finds them in no answer. The dictation checker's prompt, the screens in reports and push notifications are masked too (section 7).
- Only the fields listed in section 1 reach an agent.
- A text that cannot be scanned in full (too large, past the match limit or the deadline, or an error) is withheld whole.
- What is recognised: the 217 gitleaks rules that apply to text (GitHub, GitLab, AWS, Anthropic, OpenAI, Slack, Stripe, Google, Azure, JWTs and so on, private keys, and gitleaks' generic assignment of a high-entropy value to a secret-looking name), and Joseph's rules for named secrets in prose, shell, YAML and JSON at any escape depth, YAML blocks with modifiers and comments, the next line after a name that ends its line, Authorization headers of any scheme, Bearer and Basic credentials, passwords in addresses, private keys with or without an END line, JSON members under secret names whole, and `name` or `key` and `value` pairs.
- Scanning is linear in practice: no pattern retries an unbounded name prefix, and the match limit and deadline bound the rest.

What it does not guarantee:

- A secret with no known shape and no recognised name: "my PIN is 4921", "the password is hunter2" (no `:` or `=`), a name outside the list (`pin`, `passcode`, `auth`), a secret split across lines, or one encoded (base64, hex, percent-encoding), spelt out or translated. After the review, also: a session or cookie value under its name inside a line that is not a whole JSON document (`log: {"session": "x"}`, and `["-p", "x"]`, `{"jwt": "x"}` there), a YAML block two levels of JSON deep inside such a line, a table whose secrets sit in a column under a header (`| user | password |`), and `-p X` with a space for any command but sshpass, docker login and mongosh. After the review of PR #172, also: a short name's value that begins with a number or a path or is several words of letters (`pass: correct horse battery`), a session's value that is a UUID, and a value after an article that reads as a sentence ("the token: refresh on expiry"), which are left as ordinary text.
- Time: gitleaks' `curl-auth-header` and `curl-auth-user` rules take time that grows with the square of a line holding many `curl -` (200 KB took 80 seconds each). The deadline withholds such a text, so it fails closed, and its copy is tried at most `max_tries/0` times.
- Low-entropy values under names only gitleaks' generic rule knows (`auth = hunter2`).
- Precision: it over-masks. `token: see the vault` loses "see the vault", `PUBLIC_KEY=ssh-rsa …` is masked, and a stray quote after a secret's name masks to the closing quote or the end of the text.
- Protection of the database: workers run as the service's user and can read it.
- The web app shows raw text, as it does today.
- The live conversation: a message or report is given to Joseph's agent as it was written, in the turn it arrives in (a task's report to Joseph, or the user's message). Masking applies to what is read back later, and to text the server scrapes (a task's screen). A brief Joseph sends goes to its task as written, which is how a password the user wants a task to use reaches it.

## 9. Tests

- A corpus, `test/support/fixtures/secrets/`, of every bypass shape from the four reviews, each as written, JSON-encoded once and twice, and inside prose, with the expected masked text. It includes the cases in `test/joseph/transcript_test.exs` now and, from the last review: a valid fragment inside JSON that fails to parse, and a 600-level document; `password: |  # comment` with an indented body; an unlisted scheme with an alphabetic credential, and a header whose value is on the next line; a value that continues after `[redacted]`; `X-SIGNING-KEY`; a token as a member name; the dotted-name benchmark; the eight-level nested number; and the "Rotated the database password" report, which must keep its build and restore results.
- Each gitleaks rule family gets a few true and false samples, and a test runs every rule over a fixed body of ordinary text (Joseph's own docs and test fixtures) to show no false alarms there.
- Property tests over random input: no crash, masking twice changes nothing, the size bound holds.
- Timing tests on the adversarial inputs in section 3.
- History: reads and search fail closed with no copy or an old version; the sweep fills them newest first; the masker writes a copy when an event commits (started under the test with the sandbox allowed); search returns the same hits as the Elixir check it replaces; a real `complete_task` report goes through both read modes.
- The masker is off in tests by default, and tests that need copies call the sweep, so a test that forgets gets placeholders, never raw text.

After the review: the corpus exists, in `test/support/fixtures/secrets/` (`leaks.txt`, 57 shapes from the reviews, each tried as written, in JSON once and twice and in prose; `ordinary.txt`, 82 lines of ordinary text with the words that mark a secret, which must come through unchanged), run by `test/joseph/secrets_corpus_test.exs`. The provider test tries every token in thirteen shapes (alone, at the end, before a space, a full stop, a comma or a colon, in brackets, square brackets, angle brackets and Markdown bold, in an address's path, as its user and in a query), where it used to add a space after each. The version test changes each part of the fingerprint and checks that the version changes. The masker has tests for an event whose copy cannot be made, a batch the database refuses, a database that refuses every row, a step that keeps failing, a live write that fails and is retried, one that never succeeds, and a copy withheld for a timeout.

## 10. Removing the old redactor, and the pull requests

`Joseph.Transcript.Redact` (936 lines) and its tests are deleted; `Joseph.Transcript` keeps the window and `shorten/2`.

1. PR 1, from this branch: `Joseph.Secrets` with the vendored rules, Joseph's rules and the bounds; every caller of `redact/1` switched to it (History still masking at read time, with the new scanner); `Joseph.Transcript.Redact` removed; the corpus.
2. PR 2, stacked on PR 1: `event_masks`, the masker and the sweep; History's reads and search on the masked copy; the History page search; docs (`CLAUDE.md`, `docs/design-spec.md`, `docs/setup.md`) and this plan updated to what was built.

Each passes `env -u PHX_SERVER mix precommit`. Neither is merged by me.

## Decisions for Garth

1. Keep raw and masked, agents reading masked only (recommended).
2. Write the copy from a masker process right after the commit (recommended), or in the writing call after its commit.
3. Strict version: placeholders until a re-mask is done (recommended), or serve the older copy meanwhile.
4. The History page searches the masked copy too (recommended), or keeps its raw search.
5. Withhold a whole string over 1 MB or past the deadline (recommended).
6. Drop the array-neighbour rule and keep the `name`/`key` with `value` pairing (recommended).
7. Scope: the last review's findings that are not about masking (boot discarding a failed cancel of a leftover conversation, a reset leaving the old agent running, internal writes to a closed log, the order of overlapping legacy conversations, `misplaced` dropped by the MCP tool and the History page hiding the budget warning) stay out of this work, for a separate task. As built, those findings, the misplaced check's budget included, are in PR #131.

## 11. The review of 13 December 2026

A security review of master at `95bfcb2` (PRs #137 and #142, with #149, #165 and #168) found that the history tools did what this plan said, but that raw event text still reached an agent or a model by other routes, and that the scanner let common tokens through in ordinary prose. Each finding, and how it was settled:

1. High. `get_task` gave a task's events as stored, to any number, after a reset too. Fixed: each event's text is masked when it is read, 100 events at most, and the task's own strings, `read_task_log`'s task name and `list_artefacts`' summaries are masked too (section 7). Section 1's claim that no tool reads workers' events back is corrected, and Joseph's instructions say that `list_tasks` and `get_task` mask what looks like a secret.
2. High. A provider token followed by punctuation was not masked, because 150 gitleaks patterns end with a quote, white space, a semicolon or the end. Fixed: the ending is widened at load time (section 2), with a test of every provider in thirteen shapes.
3. Medium. Token formats and name shapes with no rule. Fixed: Claude Code OAuth and Tailscale tokens, Markdown round names, Unicode spaces and colons, `pw`, `pwd`, `PASS` and `DB_PASS`, cookies, a token as an address's user, query secrets, `mysql -pX`, `sshpass -p X`, the JSON shapes and table cells (section 2), with the corpus of section 9 and its counterpart of ordinary text.
4. Medium. The dictation checker's prompt held raw messages, cut before anything masked them. Fixed: it reads the masked copies and cuts after (section 7).
5. Medium. One failure ended a sweep and answered `sync/1` with `:ok`, and a failed live write waited an hour. Fixed (section 4).
6. Low to medium. The screen in `task_blocked` and `task_stalled` reports was not masked. Fixed: masked, then shortened (section 7).
7. Low. The version did not cover all that decides what is masked, and a copy withheld for a timeout was current for ever. Fixed (section 4).
8. Low, for a decision. Push notification bodies were raw. Garth asked for it to be fixed: masked, then cut to 300 characters, with a generic body when a message cannot be checked in time (section 7).
9. Tests that passed without proving the property. Fixed: the version test changes each part of the fingerprint, the provider test no longer adds a space, the end-to-end test calls every tool, the masker's failures are tested, and the corpus exists (section 9).

The known limit stands: workers run as the service's user and can open the database. Masking keeps secrets out of what the server gives agents and models; it does not keep a worker that goes looking out of the file.

## 12. The reviews of PR #172

A fresh review of PR #172 at `679ee86` (Fable) recommended merging, with nine defects to fix, and a cross-review by Copilot CLI (Codex was out until 19 December) raised nine more points, checked against the code before fixing. Each, and how it was settled:

Fable:

1. Medium. `generic-api-key` still needed white space after the value, so names only it knows leaked before `,` `)` `**` `>` `]`. Fixed: its ending and the opening before its value are widened by those characters only (section 2); no new match over 536,853 lines.
2. Medium. `pass`, `pw` and `pwd` masked test results and paths. Fixed: the short names are a rule of their own whose value must look like a secret, `PWD` alone is the working directory, and the JSON walk does the same (sections 2 and JSON). Every shape the review listed is in `ordinary.txt`.
3. Low to medium. False alarms from the query, table, cookie and JSON rules, and in task names. Fixed: a query value must look like a secret and a named-secret match in a query is left to it; a table cell that is a type, a number, a capitalised name or has brackets stays; a cookie header that begins with an attribute or has no value of six characters stays; a session's UUID, `{"cookie": "accepted"}`, `--no-token`, `-token` and `["--pass", "2"]` stay; and a value of plain words after an article reads as prose. Each shape is in `ordinary.txt`, and every `leaks.txt` case is still masked.
4. Low. Each live copy given up on added a sweep timer for good. Fixed: one timer (section 4).
5. Low. A copy that always times out was scanned again in every sweep. Fixed: eight tries at most under one version, and the review's slow JSON documents now scan in under a second (section 4). A lower size cap was not added: the cap on tries bounds the cost, and a cap below 1 MB would withhold long reports for good.
6. Low. A token in Markdown underscores was not masked. Fixed: the scanner reads underscores round a word as spaces.
7. Low. `get_task`'s wrapping used one of the three levels of JSON. Fixed (section JSON).
8. For a decision. `stopped_without_report` and `turn_failed` carried harness text upstream unmasked. Fixed: masked, then shortened, as `task_blocked` (section 7).
9. Tests. `ordinary.txt` has every shape above (126 lines, from 82) and `leaks.txt` the new ones (94 shapes, from 57); `no_raw_text_test.exs` seeds a real schedule (whose prompt `list_schedules` now masks), widget and memory, and checks that the widget and the memory refuse the secrets; the masker has tests with `retry_sweep` on, of the single timer, of the live retry of a copy withheld for a timeout up to the limit, and of a step past a conversation with nothing to mask. The gaps the review listed that were cheap are closed too: `docker login -p`, `redis-cli -a`, `mongosh -p`, `curl -b 'sid=x'`, `7z -px`, `zip -P`, `ldapsearch -w`, `openssl -pass pass:`, `smbclient -U user%x`, `["-p", "x"]`, `{"jwt": "x"}`, cookie jars, `?code=`, `?session=`, `;jsessionid=`, `user: bob pass: x`, `login/pass: admin/x`, a `### Password` heading and a zero-width joiner before the colon.

Copilot (Terra and Gemini):

- High. `send_to_task` with an earlier input's idempotency key gave that input's body back as written, and `get_task` lists the keys. Confirmed and fixed: `start_task` and `send_to_task` give the body back masked.
- High. `react_to_user` gave back the quote of the user's message as written. It names only a message of the conversation in use, which Joseph's agent was given as written, so nothing new was exposed; masked all the same, since it costs nothing.
- Medium. A quoted cookie value (`Cookie: sid="x"`) leaked. Confirmed and fixed.
- Medium. A table's code span had to have a capital, digit or symbol, so `` `correcthorsebatterystaple` `` leaked. Confirmed and fixed: a code span is masked unless it names a type.
- Medium. `Masks.step/2` went past masked conversations inside one step, so after a failure the sweep passed over the wrong one and repeated the backoff. Confirmed and fixed (section 4).
- High, by design. Live user messages and reports reach Joseph's agent as written (section 8). Left as it is: Joseph has to read what the user and its tasks say, and masking them live would hide a password the user wants a task to use. Masking applies to what is read back later.
- Medium. A worker's event whose session kind could not be read stayed in the masker's unwritten set once the kind was read, so `sync/1` answered `:incomplete` for good. Confirmed and fixed.
- Low to medium. `get_task` crashed on an event JSON cannot encode, through `Jason.encode!` in the placeholder. Confirmed and fixed: the event is withheld.
- Low. `mysql -p\"x\"` and `sshpass -p \"x\"` with escaped quotes in a line that is not JSON leaked. Confirmed and fixed: a command's quoted value may have backslashes before its quotes.

An Astra review was due before merging. PR #172, which holds these fixes, was merged on 14 December 2026 with no such review recorded on it.
