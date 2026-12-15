# How Omarchy gets usage and limits for each agent

*Status, 14 December 2026: research of 11 December 2026, kept as written. Phase 1 of plan usage is built on it (`Joseph.Usage`); [Where the usage figures come from](harnesses.md#where-the-usage-figures-come-from) says what Joseph reads today.*

A reference for GitHub issue #58. Joseph tracks usage for Claude Code, Codex and GitHub Copilot. Omarchy 4.5 tracks 23 agents and providers, and this note records how each one gets its figures, so that we can copy a method when we add an agent.

Source: [basecamp/omarchy at v4.5.0](https://github.com/basecamp/omarchy/tree/v4.5.0), commit `ac2690cd7be4f47e4a255f5e2e78d904d436b068`. Everything below comes from that code and its docs, plus vendor documentation. Where a statement is my own reading rather than something a source says, it is marked *(inference)*. Line numbers refer to that tag. I did not run any Omarchy script and read no credentials while writing this.

Permalink shorthand used in this file:

- `bin/<id>` is `https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-<id>`
- `collectors.py` is `https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py`
- `README` is `https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/README.md`
- `contract` is `https://github.com/basecamp/omarchy/blob/v4.5.0/docs/agent-usage-collectors.md`

Each link in the sections below spells the URL out in full.

## Common refresh and caching model

- **One collector per agent.** `bin/omarchy-agent-usage-<id>` is a Python script that prints one JSON record. [`omarchy-agent-usage-update`](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-update#L67-L77) runs every collector in parallel, writes each record to `~/.local/state/omarchy/agents/usage/<id>.json`, and the panel only reads those files. The record contract is in [`docs/agent-usage-collectors.md`](https://github.com/basecamp/omarchy/blob/v4.5.0/docs/agent-usage-collectors.md#L48-L97).
- **Panel schedule.** [`Main.qml` L125-L154](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/Main.qml#L125-L154): a normal run every `refreshIntervalSec` (default 900 s, minimum 30). While an agent with two or more registered accounts has its active account within 15 points of its switch threshold (80 % at the default 95 %), the run becomes `--limits-only` every 180 s. So the 180 s cadence is not "near any limit". It applies only to multi-account agents (Claude, Codex, Grok). A collector that sets `retryAdvised` is re-run alone after 30 s ([L99-L116](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/Main.qml#L99-L116)). A refresh button passes `--force`.
- **Three run modes.** Normal runs reuse a local transcript scan for 20 s (`SCAN_REUSE_SECONDS`), `--limits-only` reuses it for 900 s, and `--force` reuses nothing ([`collectors.py` L56-L61](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L56-L61), [L521-L525](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L521-L525)). The limits probe itself is reused for `PROBE_MIN_INTERVAL_SECONDS = 15` unless `--force`.
- **Per-credential limits cache.** `LimitsCache` ([L3451-L3528](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3451-L3528)) keeps the last good answer in `$XDG_CACHE_HOME/omarchy/agent-usage/<id>-limits-<hash>.json`, where the hash identifies who the credential signs in as, so another account never sees it. On a failed check the collector shows that answer with `limitsStale: true` and the age of the measurement. A kept window whose reset time has passed comes back at 0 % with no reset time, not dropped ([`open_limits` L3435-L3448](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3435-L3448)). Reset times are only ever the service's own.
- **HTTP.** All requests go through `open_json` ([L3591-L3633](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3591-L3633)): `urllib`, redirects refused so a token never follows a 3xx, a 1 MiB body cap, and an overall deadline of three times the timeout. `HttpError` ([L3546-L3566](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3546-L3566)) separates a refusal (`status`), a transport failure (no reply at all) and a bad body. Only transport failures set `retryAdvised`. Where an endpoint can be overridden by an environment variable, `trusted_endpoint` ([L3636-L3647](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3636-L3647)) allows https anywhere and plain http only to loopback.
- **Status vocabulary.** `""` (healthy, or stale-but-kept), `Waiting for auth`, `Sign-in expired` (credential refused), `Limits paused` (access token lapsed, the agent's own CLI will renew it), `<Name> limits unavailable`, `Balance unavailable`, `Out of credits` ([contract L70-L85](https://github.com/basecamp/omarchy/blob/v4.5.0/docs/agent-usage-collectors.md#L70-L85)).
- **Credentials are read, not managed.** The contract says a collector never writes an agent's own files and refreshes a token only where the agent's CLI does the same under its lock ([contract L15](https://github.com/basecamp/omarchy/blob/v4.5.0/docs/agent-usage-collectors.md#L15)). One collector does refresh and write a credential file: Kimi. Every other one only reads.
- **Local stats are separate from limits.** Token and prompt counts come from each agent's own session files, split by billing provider. This note covers only where limits, balances and plans come from, plus what local data feeds the figures where there is no remote source.

## Summary table

"Documented?" is about the exact request Omarchy makes, judged against the vendor's own docs. *Private* means no vendor documentation was found.

| Agent (id) | Method | Credentials | Figures | Documented? | Notes |
|---|---|---|---|---|---|
| Claude Code (`claude`) | `GET api.anthropic.com/api/oauth/usage` with beta header | OAuth access token from `~/.claude/.credentials.json`; never refreshed | 5-hour, 7-day, model-scoped windows, plan | Private. The status line's `rate_limits` is the documented route | 429 handled by keeping figures under 15 min old |
| Codex (`codex`) | `codex -s read-only -a on-request app-server`, JSON-RPC `account/rateLimits/read` | The CLI's own login in `CODEX_HOME`; the CLI refreshes it | Every bucket's primary and secondary window, spend cap, plan, reset credits | Method documented (app-server docs); response shape only in generated schema. app-server is "for development and debugging and may change" | One process per probe |
| Grok (`grok`) | `GET cli-chat-proxy.grok.com/v1/billing` (`?format=credits` first) | `key` in `~/.grok/auth.json`; never refreshed | Weekly or monthly credit percent, reset, plan from a cache file | Private | Expiry checked locally before any request |
| Cursor (`cursor`) | Connect RPCs on `api2.cursor.sh` (`DashboardService`) | CLI `auth.json` or editor `state.vscdb` token; never refreshed | Included total, auto, named, on-demand meters, plan, 7 days of tokens | Private | Presents itself as `x-cursor-client-type: cli` |
| Grok Bot (`grokbot`) | `POST .../GetSandUsageStatus` on `api2.cursor.sh` | Same Cursor token | One weekly meter, plan | Private | Limit only; needs a Cursor sign-in |
| Copilot (`copilot`) | `GET api.github.com/copilot_internal/user` | `COPILOT_QUOTA_TOKEN`, `GH_TOKEN`, `GITHUB_TOKEN` or `gh auth token` | Monthly premium-interactions credits, plan, reset date | Private; GitHub documents a different user billing endpoint | Fallback is a local estimate from a configured budget |
| Antigravity (`agy`) | `POST` `v1internal:loadCodeAssist` and `:retrieveUserQuotaSummary` on `daily-cloudcode-pa.googleapis.com` | agy keyring or token file, or omp, pi, opencode sign-ins; never refreshed | 5-hour and weekly windows per model group, plan | Private. `agy usage --json` is documented but unused | User-Agent is the literal `antigravity` |
| Devin (`devin`) | None. Reads the CLI's cached `user_status.*.bin` | None | Daily and weekly windows, credit buckets, plan | Private cache format, decoded by hand | No network call at all |
| Kimi Code (`kimi`) | `GET api.kimi.com/coding/v1/usages` | `KIMI_API_KEY` or `credentials/kimi-code.json`; **refreshed and rewritten by Omarchy** | 5-hour, weekly, monthly windows | Private | Only collector that writes a vendor credential |
| Kimchi (`kimchi`) | `GET {gateway}/v1/credits` and `/v1/budget` | `KIMCHI_API_KEY` or `~/.config/kimchi/config.json` | Plan, prepaid balance, spend budgets | Private | Each endpoint falls back on its own |
| MiniMax (`minimax`) | `GET api.minimax.io/v1/token_plan/remains` | `MINIMAX_API_KEY`, `mmx` config, or opencode, pi, omp stores | 5-hour and weekly windows | Partly. The docs show a different path | Docs say Token Plan is closed to new buyers |
| Muse (`muse`) | `POST api.meta.ai/muse-code/key` | OAuth token in `~/.config/muse/auth.json`; never refreshed | Session and weekly percent, plan | Private | The call mints a Model API key as a side effect |
| OpenCode (`opencode`) | `GET opencode.ai/zen/go/v1/usage` (Console session: `/inference/go/v1/usage`) | Env key, opencode DB or auth.json, pi, omp, or Console session | Rolling, weekly, monthly percent | Documented, at `/inference/go/v1/usage` | A key without a Go plan is re-asked hourly |
| Z.ai (`zai`) | `GET api.z.ai/api/monitor/usage/quota/limit` | `zai.json`, env, pi or omp `.env` or `auth.json` | 5-hour and weekly windows, plan level | Private | Raw key in `Authorization`; errors come as HTTP 200 |
| Ollama Cloud (`ollama`) | `GET ollama.com/api/balance`, then `POST /api/me` | `OLLAMA_API_KEY`, config, pi or omp `auth.json` | Session and weekly percent, or monthly credits, purchased balance, plan | Documented (`/api/balance`); `/api/me` not found | Docs ask for one poll a minute |
| OpenRouter (`openrouter`) | `GET /api/v1/key`, `/credits`, `/activity` | Inference key; management key for `/activity` and `/credits` | Key limit meter, prepaid balance, 30-day tokens | Documented. `/credits` is management-key only, yet Omarchy tries an inference key | `remaining` is computed by Omarchy |
| DeepSeek (`deepseek`) | `GET api.deepseek.com/user/balance` | `DEEPSEEK_API_KEY`, pi, omp, opencode, dsh files | Prepaid balance per currency | Documented | No windows |
| Fireworks (`fireworks`) | `billingUsage`, `:getBalance`, `usageCosts:query`, `billing/summary` | `FIREWORKS_API_KEY`, `auth.ini`, pi, opencode | Daily tokens by model, balance (live or estimated) | Billing endpoints documented; `:getBalance` not | Balance is mostly `fundedAmount` minus spend |
| Synthetic (`synthetic`) | `GET api.synthetic.new/v2/quotas` | `SYNTHETIC_API_KEY`, pi, omp, opencode | Rolling 5-hour, weekly credits, hourly search, free tool calls | Endpoint documented; most fields only third-party | Request does not count against quotas |
| Hermes (`hermes`) | None. Reads Hermes' `state.db` | None | Local tokens and prompts only, no limits | n/a | Nous Portal rows only |
| Mistral Vibe (`vibe`) | None. Reads Vibe's session store and `whoami_cache.json` | None | Local tokens, plan name from cache, no limits | n/a | Mistral publishes no usage limits (Omarchy's claim) |
| Qwen Code (`qwen`) | None. Reads chat JSONL | None | Local tokens only, no limits | n/a | Alibaba shows quota on its console only (Omarchy's claim) |
| Local models (`local`) | None | None | Local tokens only | n/a | Complement of the other collectors |

Agents whose figures need no credentials: Devin, Hermes, Vibe, Qwen and Local. Agents on vendor-documented endpoints: OpenCode, Ollama Cloud, OpenRouter, DeepSeek, Synthetic and the Fireworks billing calls. Agents where Omarchy impersonates the vendor's own client in a header: Cursor, Grok Bot and Antigravity.

## How Joseph does it

Joseph currently tracks three agents, and the methods differ from Omarchy's.

- **Claude Code.** Read `rate_limits` from the status-line JSON, which is the documented route: `rate_limits.five_hour` and `rate_limits.seven_day` each carry `used_percentage` (0 to 100) and `resets_at` (Unix seconds), and a `spend_limit` object exists behind a Claude apps gateway ([status line docs](https://code.claude.com/docs/en/statusline)). It appears only for Pro, Max and Ultra subscribers, only after the first API response in a session, and each window can be absent. The docs list no per-model window, so each model's own limits come from the OAuth usage endpoint that Omarchy uses (`Joseph.Usage.ClaudeApi`), through its `limits` array, with Claude Code's access token read from `.credentials.json` and never refreshed. The endpoint is undocumented, so it can change or rate-limit us without notice; Joseph asks it every 30 minutes by default, and never more often than every 15, and only while a Claude Code session has been active.
- **Codex.** Start `codex app-server` at the first check and call `account/rateLimits/read` on it, as Omarchy does, but keep the process for further checks and stop it after ten minutes with none (`JOSEPH_USAGE_CODEX_IDLE`), so that checks close together do not each pay for a process start. The server also emits `account/rateLimits/updated` whenever the limits change, a sparse update that could be merged into the last read or trigger a refetch; Joseph does not use it yet.
- **Copilot.** Start Copilot CLI's headless server (`copilot --headless --stdio`) for each check and ask it `account.getQuota` and `account.getCurrentAuth`, which use none of the allowance, in place of the private `copilot_internal/user` endpoint Omarchy calls. Both methods are marked experimental (checked against Copilot CLI 1.0.108). They give the monthly `premium_interactions` allowance, the account and the plan, but not the session and weekly rate limits that Copilot shows in its own `/usage`.

## Claude Code

**What it calls.** `GET https://api.anthropic.com/api/oauth/usage` with headers `Authorization: Bearer <access token>`, `anthropic-beta: oauth-2025-04-20` and `Accept: application/json`, timeout 10 s. [`bin/claude` L66](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L66), [L533-L592](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L533-L592). Confirmed.

**Credentials.** `claudeAiOauth` in `<CLAUDE_CONFIG_DIR or ~/.claude>/.credentials.json`: `accessToken`, `expiresAt`, `refreshTokenExpiresAt`, `subscriptionType`, `rateLimitTier` ([L368-L385](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L368-L385)). The plan label also reads `oauthAccount.userRateLimitTier` or `organizationRateLimitTier` from the CLI profile (`~/.claude.json`, or `<home>/.claude.json`), because an account upgrade does not restamp the credentials' tier ([L391-L427](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L391-L427)). Omarchy never refreshes the token. A lapsed access token reads `Limits paused` while the refresh token stands, otherwise `Sign-in expired`, and the last figures are kept ([L611-L643](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L611-L643)). The code only reads the file on disk. I saw no keychain handling, which matters on macOS *(inference: Omarchy targets Linux)*.

**Figures.** `five_hour` becomes "Session (5-hour)" and `seven_day` "Weekly (7-day)", each from `utilization` (a percentage, so 0.6 means 0.6 %) and `resets_at`. Model-scoped windows come only from the `limits` array: each entry's `scope.model.display_name` or `id`, `kind` (decides Session, Weekly or Monthly), `percent` and `resets_at`. The legacy keys such as `seven_day_opus` are ignored because they stay null ([L430-L531](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L430-L531), [L572-L592](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L572-L592)). The plan is a label such as "Max 5x".

**Errors.** 429: help text with `retry-after`, and cached figures measured within 900 s (`CURRENT_ENOUGH_SECONDS`, [L67-L71](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L67-L71)) still count as current. 401 or 403: `Sign-in expired`. Any other status: kept figures go stale. Transport failure: `retryAdvised`. An answer with no windows is a failed check ([L533-L680](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-claude#L533-L680)).

**Documentation.** The endpoint and the beta header appear in no official Anthropic page I could find. Only third-party write-ups describe it, and they report aggressive 429s. The supported alternative is the status line `rate_limits` above. The Usage and Cost Admin API ([docs](https://platform.claude.com/docs/en/build-with-claude/usage-cost-api)) is legacy, needs an Admin key, is unavailable on Team plans and individual accounts, and covers Console API usage, not subscription windows. No disagreement between Omarchy and the vendor docs, because the docs say nothing about the endpoint.

## Codex

**What it calls.** It starts `codex -s read-only -a on-request app-server` with the account's `CODEX_HOME`, then sends over stdin and stdout, as JSON lines: `initialize` (client name `omarchy-agent-usage`), the `initialized` notification, `account/rateLimits/read`, and `account/read` only as a fallback for the plan, with a 2 s timeout. Each request waits 8 s ([`bin/codex` L243-L291](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L243-L291), [L550-L664](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L550-L664)). Confirmed: one process per probe, terminated in `finally` ([L663-L676](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L663-L676)). Omarchy avoids starting it when it can: no `auth.json` and no `CODEX_ACCESS_TOKEN` means `Waiting for auth`, and an API-key login (which has no plan limits) shows local stats only, because the app-server syncs the plugin list with a git fetch on every start ([L559-L574](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L559-L574)).

**Credentials.** Whatever login the CLI holds in `CODEX_HOME` (default `~/.codex`), or `CODEX_ACCESS_TOKEN` for the primary home. Omarchy touches no token. The app-server refreshes its own.

**Figures and fields.** Buckets come from `rateLimitsByLimitId` (the `codex` bucket first), else the legacy `rateLimits`. For each bucket, `primary` and `secondary` windows: `usedPercent`, `windowDurationMins` (10080 is "Weekly (7-day)", other whole hours "Nh window") and `resetsAt` (Unix seconds). Non-general buckets use `limitName` as a model-specific title. Also `planType` (mapped to names such as Pro 200, Business), `individualLimit` (`limit`, `used`, `remainingPercent`, `resetsAt`) as a "Spend limit" meter, and `rateLimitResetCredits.credits[]` with status `available` and `expiresAt` ([L294-L450](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L294-L450), [L480-L492](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L480-L492)).

**Errors.** An RPC error whose message contains "auth" becomes `Waiting for auth`, any other error `Codex limits unavailable`. A silent server or one that died with a network error in stderr (`dns error`, `connection refused`, `timed out` and the like) sets `retryAdvised` ([L65-L76](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L65-L76), [L650-L664](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L650-L664)). A failed probe keeps the last good limits for that login ([L725-L778](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-codex#L725-L778)). A successful answer, including a plan with no windows, is reused for 15 s.

**Documentation.** The OpenAI CLI reference labels `codex app-server` experimental and says it is "primarily for development and debugging and may change without notice" ([CLI reference](https://learn.chatgpt.com/docs/developer-commands?surface=cli)). The [app-server doc](https://learn.chatgpt.com/docs/app-server) lists `account/rateLimits/read` ("fetch ChatGPT rate limits") and the `account/rateLimits/updated` notification, and does not tag them experimental. It gives no response example. The response shape comes from the generated TypeScript in the [`openai/codex` repo](https://github.com/openai/codex/tree/main/codex-rs/app-server-protocol/schema/typescript/v2/): `GetAccountRateLimitsResponse` with `rateLimits`, `rateLimitsByLimitId`, `rateLimitResetCredits`, and `RateLimitSnapshot` with `primary`, `secondary`, `credits`, `individualLimit`, `planType`. The flags `-s read-only -a on-request` are valid.

## Grok (xAI)

**What it calls.** `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`, the answer behind Grok's own `/usage` view. For a unified-billing account it also asks `GET /v1/billing` for the monthly quota. Headers: `Authorization: Bearer`, `Accept`; timeout 8 s ([`bin/grok` L49-L52](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L49-L52), [L245-L325](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L245-L325)).

**Credentials.** The first entry in `<GROK_HOME or ~/.grok>/auth.json`: `key` is the bearer token, with `expires_at`, `refresh_token` and `user_id` read for checks. Omarchy never refreshes it. The token lives about six hours (a code comment) and Grok renews it on start. Omarchy checks `expires_at` locally first: past it with a refresh token under 30 days old gives `Limits paused` and makes no request, otherwise `Sign-in expired` ([L53-L55](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L53-L55), [L258-L276](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L258-L276)).

**Figures.** A Weekly or Monthly window from `config.currentPeriod.type` and `.end` (reset), and `config.creditUsagePercent`. Protobuf JSON omits zeros, so a missing percentage in a live period means 0 %. The monthly figure is `config.used / config.monthlyLimit` with `config.billingPeriodEnd` ([L193-L242](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L193-L242)). The plan is `settings.subscription_tier_display` in `<home>/settings_cache.json` (a local file, [L184-L190](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grok#L184-L190)).

**Errors.** 401 or 403 is `Sign-in expired`, transport failure sets `retryAdvised`, and kept limits go stale. Cache is per `user_id`, 15 s.

**Documentation.** Private. `cli-chat-proxy.grok.com` and `/v1/billing` appear in none of xAI's public docs that I could find. xAI documents the plans in prose ([usage limits](https://docs.x.ai/x-subscription/usage-limits)) but offers no API for them. The 30-day refresh lifetime is a code comment attributed to "Grok's docs", which I could not confirm.

## Cursor

**What it calls.** Connect-protocol JSON over `POST https://api2.cursor.sh/aiserver.v1.DashboardService/<Method>`, timeout 20 s, headers `Content-Type`, `Connect-Protocol-Version`, `Authorization: Bearer` and `x-cursor-client-type: cli`. Methods: `GetCurrentPeriodUsage` and `GetPlanInfo` (empty bodies), and `GetAggregatedUsageEvents` once per local day for seven days with `startDate` and `endDate` as epoch-millisecond strings ([`bin/cursor` L55-L57](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-cursor#L55-L57), [L102-L152](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-cursor#L102-L152)). `CURSOR_API_ENDPOINT` can move the host and must pass `trusted_endpoint`.

**Credentials.** `cursor_token()` ([`collectors.py` L3732-L3761](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L3732-L3761)): `CURSOR_AUTH_TOKEN`; with `CURSOR_API_KEY` set, only the access token the CLI traded that key for (the key itself is never sent); the CLI's `auth.json` (`CURSOR_AUTH_PATH`, default `~/.config/cursor/auth.json`); then the editor's `state.vscdb` (`cursorAuth/accessToken`, read-only). A lapsed token (JWT `exp`) gives way to one that has not lapsed. Never refreshed. All lapsed gives `Limits paused` with no request.

**Figures.** `planInfo.planName`; `planUsage.totalPercentUsed` ("Included total"), `autoPercentUsed`, `apiPercentUsed` (percentages); `billingCycleEnd` (reset, epoch ms); `spendLimitUsage.individualLimit` and `individualUsed` (cents) for an on-demand meter; `planInfo.includedUsagePeriod` decides weekly or monthly. Token counts come from `aggregations[]` with `modelIntent`, `inputTokens`, `outputTokens`, `cacheReadTokens` and `cacheWriteTokens`. Omarchy deliberately never divides dollars into an allowance ([L291-L341](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-cursor#L291-L341)).

**Errors.** 401 or 403 `Sign-in expired`; a `GetPlanInfo` failure alone keeps the cached tier; kept meters go stale on failure ([L373-L449](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-cursor#L373-L449)). The week of tokens is reused 20 s, or 900 s on `--limits-only`.

**Documentation.** Private. These are the dashboard's own RPCs. Cursor documents team-scoped Admin and Analytics APIs ([admin](https://cursor.com/docs/account/teams/admin-api), [analytics](https://cursor.com/docs/account/teams/analytics-api)), which cannot give an individual's meters *(inference)*.

## Grok Bot

**What it calls.** `POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus` with body `{}`, same headers as Cursor, timeout 15 s ([`bin/grokbot` L44](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grokbot#L44), [L58-L87](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-grokbot#L58-L87)). The host is a constant, with no override.

**Credentials.** Exactly `cursor_token()`. With no Cursor sign-in the record stays unused; Grok Bot never asks for a sign-in itself.

**Figures.** `hasNonZeroIncludedLimit` must be true. One "Weekly" meter from `usagePercent` and `nextResetTimestampUtc`; plan from `grokPlanLabel`. Limit only, no local stats.

**Errors.** As Cursor: lapsed token gives `Limits paused`; 401 or 403 `Sign-in expired`; transport failure `retryAdvised`.

**Documentation.** Private RPC. [Cursor's Grok Bot plans page](https://cursor.com/help/grok-bot/plans) describes a weekly included allowance. One search snippet of that page suggests that for subscribers on The X Subscription Grok Bot draws on the same pool as Cursor, which would disagree with Omarchy's "metered apart from Cursor's plan" ([README L146-L148](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/README.md#L146-L148)). I did not open the page, so treat that as unverified.

## Copilot

**What it calls.** `GET https://api.github.com/copilot_internal/user`, headers `Authorization: Bearer`, `Accept`, `User-Agent: omarchy-agent-usage`, timeout 6 s ([`bin/copilot` L88-L89](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L88-L89), [L656-L715](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L656-L715)). It runs `gh auth token --hostname github.com` only when it must ask and no environment token is set. The quota is asked only where the Copilot CLI home exists (`COPILOT_HOME` or `~/.copilot`), or when the optional `~/.config/omarchy/agents/copilot.json` says `remote: true` ([L899-L904](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L899-L904)).

**Credentials.** `COPILOT_QUOTA_TOKEN`, then `GH_TOKEN`, then `GITHUB_TOKEN`, then `gh auth token` ([L568-L642](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L568-L642)). Read only. The cache for a `gh` token is keyed on the user in `hosts.yml`, so a fresh cache avoids running `gh`.

**Figures.** From `quota_snapshots.premium_interactions`: `entitlement`, `credits_used` (else `remaining`, `quota_remaining` or `percent_remaining`), `unlimited`; plus `quota_reset_date_utc` and `copilot_plan`. One "Monthly allowance" meter, account-wide. Without the remote answer, a configured `monthlyCredits` gives a meter marked "(est.)" from local CLI spend, resetting on the 1st at 00:00 UTC ([L832-L873](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L832-L873)). Local stats come from `session-store.db` (`assistant_usage_events`, cost in nano AI units, 1e9 per credit).

**Errors.** Reasons `http-<status>`, `unreachable` (sets `retryAdvised`), `bad-payload`, `no-quota`, `no-token`. 401 or 403 is `Sign-in expired`; failures keep the last answer stale ([L668-L707](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L668-L707), [L754-L786](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L754-L786)).

**Documentation.** The endpoint is private (`copilot_internal`, not on docs.github.com). Omarchy says GitHub has no supported personal-account usage API ([L7-L8](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-copilot#L7-L8)). GitHub's [billing usage REST docs](https://docs.github.com/en/rest/billing/usage) list `GET /users/{username}/settings/billing/premium_request/usage`, which partly disagrees. I did not check that it returns the remaining quota or reset date, and it applies only to users who bought their own plan.

## Antigravity (`agy`)

**What it calls.** Google's Cloud Code API at `https://daily-cloudcode-pa.googleapis.com` (`CLOUD_CODE_URL` overrides it only when it starts with `https://`; otherwise the default is used silently). Two POSTs with a JSON body, timeout 8 s: `/v1internal:loadCodeAssist` with `{}` for the plan, then `/v1internal:retrieveUserQuotaSummary` with `{"project": <cloudaicompanionProject>}`. The `User-Agent` is the literal `antigravity` ([`bin/agy` L64](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L64), [L340-L350](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L340-L350), [L421-L441](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L421-L441)). For an omp sign-in that has lapsed it shells out to `omp usage --json --provider google-antigravity` so that omp renews the login ([L473-L529](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L473-L529)).

**Credentials.** Tried in order, freshest expiry first, lapsed tokens never sent ([L203-L205](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L203-L205), [L374-L386](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L374-L386)): agy's own sign-in (Secret Service entry `service=gemini username=antigravity` via `secret-tool`, else `antigravity-oauth-token` under `AGY_DIR`); omp's `auth_credentials` row in `~/.omp/agent/agent.db`; pi's `auth.json` entry `google-antigravity`; opencode's `google` entry, only if the Antigravity plugin's `antigravity-accounts.json` exists. A 401 or 403 moves to the next. Omarchy never writes these stores. The cache key is the account email.

**Figures.** Plan from `paidTier` then `currentTier` (`name`, `id`) mapped to Ultra, Pro, Free. Windows from `groups[]` (`displayName`, `buckets[]`) or top-level `buckets[]`: bucket `window` `5h` is "Session (5-hour)", `weekly` is "Weekly (7-day)". Other groups (Claude and GPT) appear only once used. Bucket fields: `remainingFraction` (used is one minus it), `remainingAmount`, `resetTime`, `disabled`, `window`, `bucketId`. A missing remaining fraction with a reset time reads as fully used, since proto3 omits zero ([L225-L337](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L225-L337)).

**Errors.** No sign-in: `Waiting for auth`. All tokens refused: `Sign-in expired`. Nothing fresh but a refresh token exists: `Limits paused`. Transport failure sets `retryAdvised`; other failures keep stale limits ([L405-L466](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-agy#L405-L466)).

**Documentation.** The `v1internal` RPCs have no public documentation. Google documents `agy usage --json` (v1.5.22 and later, not available with a Gemini API-key sign-in) in the [CLI docs](https://antigravity.google/docs/cli/commands/usage?app=antigravity-ide), and the [plans page](https://antigravity.google/docs/plans) describes the 5-hour and weekly limits without numbers. Omarchy does not use the CLI command.

## Devin

**What it calls.** Nothing over the network. It reads `user_status.*.bin` files in `DEVIN_CACHE_DIR` or `$XDG_CACHE_HOME/devin/cli`, each a JSON wrapper with a base64 `payload` (a protobuf `GetUserStatus` answer) and `fetched_at_secs`, which the Devin CLI writes when it starts ([`bin/devin` L354-L356](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-devin#L354-L356), [L416-L429](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-devin#L416-L429)). It decodes the protobuf by hand ([L253-L351](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-devin#L253-L351)).

**Credentials.** None. It looks only at the modification time of `credentials.toml` so that it ignores caches fetched before the last sign-in, and keeps its own `devin-sign-in.json` (file names and mtime, no tokens) in its cache folder ([L362-L399](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-devin#L362-L399)).

**Figures.** Field numbers as Omarchy decodes them: `UserStatus` field 13 is `PlanStatus` (daily and weekly percent remaining at 14 and 15, resets at 17 and 18, credits used at 5 to 7, plan end at 3); field 1 of that is `PlanInfo` with tier, name and credit grants. Windows "Daily" and "Weekly" (used is 100 minus percent remaining), hidden when the plan says so; credit plans show "Prompt credits", "Flow credits" and "Flex credits" resetting at plan end. These field numbers were reverse-engineered *(inference)*.

**Errors.** A cache older than 900 s (`LIMITS_CURRENT_ENOUGH_SECONDS`) is shown stale. After a new sign-in, until the CLI runs again, the status says to start Devin ([L450-L472](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-devin#L450-L472)).

**Documentation.** The cache file and the protobuf layout are undocumented internals. Devin documents an ACU consumption API for Enterprise only ([docs](https://docs.devin.ai/api-reference/v3/consumption/consumption-daily.md)), which would not give these windows *(inference)*.

## Kimi Code

**What it calls.** `GET {KIMI_CODE_BASE_URL or https://api.kimi.com/coding/v1}/usages` (or all of `KIMI_USAGE_URL`), `Authorization: Bearer`, timeout 15 s. The bearer goes only to `kimi.com` or `kimi.ai` hosts over https ([`bin/kimi` L61-L70](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L61-L70), [L112-L124](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L112-L124), [L334-L341](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L334-L341)). To refresh: `POST {https://auth.kimi.com}/api/oauth/token`, form-encoded, `grant_type=refresh_token` with the CLI's hard-coded `client_id` ([L170-L203](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L170-L203)).

**Credentials.** `KIMI_API_KEY` (used as is), else `credentials/kimi-code.json` (`access_token`, `refresh_token`, `expires_at`, ...) under `KIMI_CODE_HOME`, else `~/.kimi-code`, else the legacy `~/.kimi` or `KIMI_SHARE_DIR` ([L86-L98](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L86-L98), [L315-L328](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L315-L328)). **This is the one collector that refreshes a token and writes the vendor's credential file**, atomically with mode 0600, under the CLI's lock (a directory lease at `<home>/oauth/kimi-code.lock`, or a flock for the legacy file). It reads the file again after the exchange and keeps a newer one if the CLI wrote meanwhile ([L141-L312](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L141-L312)). This sits against the contract's rule of never rewriting another harness's store (contract L15), which allows it only "under its lock".

**Figures.** New shape: `limit_5h` ("Session (5-hour)"), `limit_7d` ("Weekly limit"), `limit_month_total` and `limit_month_code`, each with `used_ratio` and a reset in `reset_at`, `resetAt`, `reset_time` or `resetTime`. Legacy shape: `usage` and `limits[]` with `detail` and `window{duration,timeUnit}` ([L369-L468](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L369-L468)). No plan or balance.

**Errors.** 401 or 403 is `Sign-in expired`, with a hint to unset `KIMI_API_KEY` if that was the source. 404: the endpoint is not available on that plan. Kept limits go stale; an empty-window plan is cached as an answer ([L334-L359](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L334-L359), [L703-L767](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimi#L703-L767)).

**Documentation.** None for `/coding/v1/usages`. Kimi's [membership docs](https://www.kimi.com/code/docs/en/kimi-code/membership.html) point to the Console for remaining quota. A third-party description exists ([CodexBar](https://github.com/steipete/CodexBar/blob/main/docs/kimi.md)). Moonshot's separate platform [usage admin API](https://platform.kimi.ai/docs/admin-api/usage.md) is documented but not used here.

## Kimchi (Cast AI gateway)

**What it calls.** Two GETs, `{gateway}/v1/credits` and `{gateway}/v1/budget`, with `Authorization: Bearer`, `Accept` and `User-Agent: omarchy-agent-usage-kimchi`, timeout 8 s. The gateway is `KIMCHI_BASE_URL`, else by region (`us` is `llm.kimchi.dev`, `eu` is `llm.eu.kimchi.dev`, `self-hosted` is `<url>/llm`), else the config's `llmEndpoint`; a self-hosted login with no URL never sends the key ([`bin/kimchi` L56](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimchi#L56), [L139-L160](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimchi#L139-L160), [L310-L322](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimchi#L310-L322)).

**Credentials.** `KIMCHI_API_KEY`, else `apiKey` or `api_key` in `~/.config/kimchi/config.json`. Read only.

**Figures.** Credits: `tier`, `tier_name` or `tierName` (plan), `remaining` (USD balance, with no funded figure), `has_credits`, `serverless`. Budget: `budgets[]` with `scope`, `budgetLimitUsd`, `totalSpendUsd`, a `period` with `startTime` and `endTime` (reset, titled Monthly or Weekly), and `providerBudgets[]` for per-provider caps ([L163-L264](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimchi#L163-L264)).

**Errors.** The two endpoints cache separately and each falls back to its own last answer. 401 or 403 on either is `Sign-in expired`; no credit left is `Out of credits`; transport failure sets `retryAdvised` ([L274-L368](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-kimchi#L274-L368)).

**Documentation.** None for `/v1/credits` or `/v1/budget`. Only the OpenAI-compatible inference API is documented ([docs.kimchi.dev](https://docs.kimchi.dev/docs/model-apis-overview)). Omarchy's own comment says they are the endpoints Kimchi's status line reads.

## MiniMax

**What it calls.** `GET {base}/v1/token_plan/remains`, `Authorization: Bearer`, timeout 12 s. Base `https://api.minimax.io`, or `https://api.minimaxi.com` for China; it must pass `trusted_endpoint` and a redirect is reported, never followed ([`bin/minimax` L55-L56](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-minimax#L55-L56), [L285-L308](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-minimax#L285-L308)).

**Credentials.** First match wins ([L94-L183](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-minimax#L94-L183)): `MINIMAX_API_KEY`; the `mmx` CLI config under `MMX_CONFIG_DIR` or `~/.mmx` (`api_key`, or `oauth.access_token`); literal keys for provider ids `minimax`, `minimax-cn`, `minimax-coding-plan` and `minimax-cn-coding-plan` in opencode, pi or omp stores. Read only, even the OAuth token. The host follows the credential's source, and `MINIMAX_BASE_URL` overrides all.

**Figures.** From `model_remains[]`: it drops rows not in the plan, picks `model_name == "general"` (else the first non-media model), then reads `current_interval_remaining_percent`, `current_interval_status`, `end_time`, `remains_time` for the 5-hour window and the `current_weekly_*` and `weekly_*` equivalents for the weekly one. Status 2 means exhausted (shown 100 %), 3 unlimited (no meter). Reset is `end_time` in epoch ms, else now plus `remains_time`. The tier label is the fixed string "Token Plan" ([L250-L282](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-minimax#L250-L282)).

**Errors.** HTTP 401 or 403, or `base_resp.status_code` 1004 or 2049, is `Sign-in expired`; other non-zero codes show `status_msg`; the probe runs under a file lock ([L296-L371](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-minimax#L296-L371)).

**Documentation.** Partly, with a mismatch. MiniMax's [Token Plan FAQ](https://platform.minimax.io/docs/token-plan/faq.md) shows `GET https://api.minimax.io/backend/account/token_plan/remains_percent` and a `mmx quota` command. Omarchy calls `/v1/token_plan/remains` and parses a `model_remains` schema that I did not find in the docs, likely the endpoint `mmx` uses *(inference)*. MiniMax's [announcements](https://platform.minimax.io/docs/token-plan/announcements.md) say Token Plan is closed to new purchases and succeeded by "M Plan", while Omarchy still labels it "Token Plan".

## Muse (Meta Muse Code)

**What it calls.** `POST https://api.meta.ai/muse-code/key` with body `{}` (`MUSE_KEY_ENDPOINT` overrides it, https or loopback), `Authorization: Bearer`, timeout 10 s. The request mints the client's Model API key. Omarchy never reads or stores the returned key and uses only the `subs_*` fields ([`bin/muse` L97-L100](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-muse#L97-L100), [L558-L587](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-muse#L558-L587)). Its comment says the TUI's `/usage` overlay shows the same figures, and that minting is idempotent.

**Credentials.** `providers.meta.access_token` in `MUSE_AUTH_PATH` or `~/.config/muse/auth.json`. Read only, never refreshed ([L511-L532](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-muse#L511-L532)).

**Figures.** `is_subs_active`, `subs_tier_name` (plan), `subs_usage.window` (`used_percent`, `window_duration_mins`, `resets_at`) as the session window and `subs_usage.weekly` as the weekly one. With no `subs_usage` it shows no meter: pay-as-you-go has no plan, and an active plan keeps its name ([L589-L632](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-muse#L589-L632)).

**Errors.** 401 or 403 is `Sign-in expired` (run `muse login`); transport failure sets `retryAdvised`; a non-JSON body gets no sooner retry ([L635-L705](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-muse#L635-L705)).

**Documentation.** None found. Coverage of Muse Code mentions `muse login` but nothing about this endpoint.

## OpenCode (Zen and Go)

**What it calls.** `GET https://opencode.ai/zen/go/v1/usage` for keys, and `GET https://opencode.ai/inference/go/v1/usage` for a Console OAuth session (adding `x-opencode-org-id`). Headers `Authorization: Bearer`, `Accept`, and a custom `User-Agent` because Cloudflare blocks urllib's default. Timeout 10 s ([`bin/opencode` L56-L60](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L56-L60), [L272-L308](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L272-L308)).

**Credentials.** In order, with a refused one handing over to the next ([L200-L219](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L200-L219)): `OPENCODE_API_KEY` or `OPENCODE_GO_API_KEY`; the `credential` table in opencode's database (read-only SQLite, providers `opencode-go` and `opencode`); `auth.json` of opencode, pi and omp; and last the Console OAuth session from the database. No refresh and no writes.

**Figures.** `usage.rolling` ("Rolling (5h)"), `usage.weekly`, `usage.monthly`, each with `percent` (0 to 100), `resetsAt` (ISO) and `status`, where `rate-limited` reads as 100 %. An alternate shape (`rollingUsage` with `usagePercent` and `resetInSec`) is also accepted. Tier label "Go" ([L248-L269](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L248-L269)).

**Errors.** 401 hands over to the next credential, and `Sign-in expired` if all are refused. 403 means no Go plan (Zen pay-as-you-go): cached as such and re-asked only after `NO_PLAN_RECHECK_SECONDS = 3600` ([L65](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L65), [L272-L391](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-opencode#L272-L391)).

**Documentation.** Documented. The [OpenCode Go docs](https://opencode.ai/docs/go/) describe `GET https://opencode.ai/inference/go/v1/usage` with a Bearer key, the three windows, and the 401 and 403 meanings. Omarchy's main path for keys, `/zen/go/v1/usage`, is not the documented one, probably an equivalent legacy path *(inference)*, and its alternate `rollingUsage` shape is not in the docs.

## Z.ai (GLM Coding Plan)

**What it calls.** `GET https://api.z.ai/api/monitor/usage/quota/limit`, or `https://open.bigmodel.cn/...` for the China platform. Headers: the raw key in `Authorization` (no `Bearer`), `Accept-Language`, `Content-Type`; timeout 15 s ([`bin/zai` L64-L68](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L64-L68), [L201-L233](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L201-L233)).

**Credentials.** First non-empty ([L138-L175](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L138-L175)): `apiKey` and `platform` in `~/.config/omarchy/agents/zai.json`; `ZAI_API_KEY`, `ZHIPU_API_KEY` or `ZHIPUAI_API_KEY`; the same names in pi or omp `.env` files; literal `key` under `zai` then `zhipu` in pi and omp `auth.json`. Read only.

**Figures.** `data.limits[]` entries of type `CREDIT_LIMIT` or `TOKENS_LIMIT`; window by `unit` and `number` (3 and 5 is the 5-hour session, 6 and 1 the weekly one); `percentage` and `nextResetTime`; plan from `data.level` ([L234-L277](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L234-L277)).

**Errors.** The API reports problems as HTTP 200 with `{success:false, code, msg}`. Codes 1000, 1001, 1003 and 1005 mean the key was rejected. A `msg` containing "coding plan" means a pay-as-you-go key: cached as no windows and re-checked hourly, with no status shown ([L225-L244](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L225-L244), [L287-L358](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-zai#L287-L358)).

**Documentation.** Not documented. Z.ai's docs describe the limits and a usage plugin ([overview](https://docs.z.ai/devpack/overview)) but not this monitor endpoint, which third-party tools call undocumented.

## Ollama Cloud

**What it calls.** `GET https://ollama.com/api/balance`, then, after a successful answer, `POST https://ollama.com/api/me` to get the plan name. `Authorization: Bearer`, timeout 10 s ([`bin/ollama` L56-L57](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-ollama#L56-L57), [L224-L268](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-ollama#L224-L268)).

**Credentials.** `OLLAMA_API_KEY`; `apiKey` in `~/.config/omarchy/agents/ollama.json`; the `ollama-cloud` key in pi or omp `auth.json` ([L83-L98](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-ollama#L83-L98)). Read only.

**Figures.** `included.session` and `included.weekly` (`remaining_percent`, `resets_at`) for a legacy plan; `included.balance_usd`, `allowance_usd` and `period.until` for monthly included credits; `purchased.balance_usd` as a balance with no funded figure. Whole account, not per model ([L180-L251](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-ollama#L180-L251)).

**Errors.** 401 or 403 is `Sign-in expired`; failures keep the cached limits and balance stale. There is no special handling of 429 or `Retry-After` ([L224-L324](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-ollama#L224-L324)).

**Documentation.** Documented: [`/api/balance`](https://docs.ollama.com/api/balance) matches the fields above. The docs set a limit of 10 requests a minute per user across keys and devices, recommend polling once a minute, and say a 429 carries `Retry-After`. Omarchy's 15 s reuse window is shorter than that recommendation, which stays under 10 a minute but ignores a 429. I found no docs page for `/api/me`.

## OpenRouter

**What it calls.** Base `https://openrouter.ai/api/v1`, all GET with `Authorization: Bearer`, timeout 15 s ([`bin/openrouter` L80-L85](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L80-L85), [L162-L180](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L162-L180)): `/key` for the key limit, `/credits` for the prepaid ledger, and `/activity` for 30 days of tokens, only with a management key.

**Credentials.** `OPENROUTER_API_KEY`; opencode, pi, omp `auth.json`; `apiKey` in `~/.config/omarchy/agents/openrouter.json`. The management key is `OPENROUTER_MANAGEMENT_KEY` or `managementKey` in that file ([L99-L141](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L99-L141)). Read only.

**Figures.** `/key`: `limit`, `limit_remaining`, `limit_reset` give a key-limit meter titled Daily, Weekly or Monthly, with no reset time; `limit: null` means no meter ([L374-L403](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L374-L403)). `/credits`: `data.total_credits` and `data.total_usage`; Omarchy computes `remaining = max(0, total_credits - total_usage)` because the API returns no such field ([L420-L436](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L420-L436)). `/activity`: `data[]` rows with `date`, `model_permaslug`, `prompt_tokens`, `completion_tokens`, `reasoning_tokens`; the record is marked `scope: "account"` ([L191-L282](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L191-L282)). Tier label is the fixed "Prepaid".

**Errors.** 401 or 403 on the key is `Sign-in expired`. A 403 from `/credits` for an inference key is cached for 24 h (`CREDITS_REFUSAL_SECONDS`) and shows no balance, not an expired sign-in. Each endpoint has its own cache and falls back separately ([L439-L543](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-openrouter#L439-L543)).

**Documentation.** Documented: [`/credits`](https://openrouter.ai/docs/api-reference/get-credits), [`/key`](https://openrouter.ai/docs/api-reference/api-keys/get-current-key), [`/activity`](https://openrouter.ai/docs/api/api-reference/analytics/get-user-activity), [management keys](https://openrouter.ai/docs/guides/overview/auth/management-api-keys). Disagreement: the `/credits` reference says a management key is required, and Omarchy probes it with an inference key anyway until it gets a 403.

## DeepSeek

**What it calls.** `GET https://api.deepseek.com/user/balance` (`DEEPSEEK_API_BASE_URL` overrides it through `trusted_endpoint`), `Authorization: Bearer`, timeout 15 s ([`bin/deepseek` L60-L63](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-deepseek#L60-L63), [L255-L311](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-deepseek#L255-L311)).

**Credentials.** `DEEPSEEK_API_KEY`, then pi, omp and opencode `auth.json`, then `$DSH_HOME/.credentials.yaml` and `$DSH_HOME/.env` ([L214-L231](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-deepseek#L214-L231)). Entries starting with `!` or `$` are skipped. Read only.

**Figures.** `is_available` and `balance_infos[]` with `currency`, `total_balance`, `granted_balance`, `topped_up_balance`. It shows the first currency holding credit. No windows. `funded` and `spent` come only from an optional `fundedAmount` in `~/.config/omarchy/agents/deepseek.json` and are then marked estimated ([L314-L328](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-deepseek#L314-L328)).

**Errors.** 401 or 403 is `Sign-in expired`. `is_available: false` or zero remaining is `Out of credits`. Failures keep the last balance stale ([L255-L383](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-deepseek#L255-L383)).

**Documentation.** Documented and consistent: [get user balance](https://api-docs.deepseek.com/api/get-user-balance).

## Fireworks

**What it calls.** Base `https://api.fireworks.ai` (`FIREWORKS_API_BASE_URL` overrides it, with `trusted_endpoint` on every request), timeout 15 s ([`bin/fireworks` L311-L358](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L311-L358)):

1. `GET /v1/accounts?pageSize=100` only when no account id is configured; exactly one account must come back.
2. `GET /v1/accounts/{id}/billingUsage` with `startTime`, `endTime`, `usageType=SERVERLESS`, `timezone`, `groupBy=model_name`, 30 days, paged ([L377-L401](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L377-L401)).
3. `GET /v1/accounts/{id}:getBalance`, a probe for the real ledger ([L429-L449](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L429-L449)).
4. When that gives nothing and `fundedAmount` is set: `POST /v1/accounts/{id}/usageCosts:query` with `{startTime, endTime, scope: "ACCOUNT"}`, falling back to `GET .../billing/summary` ([L403-L483](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L403-L483)).
5. `GET /v1/accounts/{id}` for `createTime`, only when `fundedAt` is not set.

**Credentials.** `FIREWORKS_API_KEY`, `~/.fireworks/auth.ini` (written by `firectl set-api-key`), pi `auth.json`, opencode `auth.json` (`fireworks-ai`). The account id comes from `FIREWORKS_ACCOUNT_ID`, config, `auth.ini` or discovery ([L170-L266](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L170-L266)). Read only.

**Figures.** Tokens per model per day from `serverlessCosts[]` (`promptTokens`, `cachedPromptTokens`, `uncachedPromptTokens`, `completionTokens`, `group.model_name`), account-wide. Balance in USD: live from `:getBalance` when the key may read it (Money `units` and `nanos`), otherwise estimated as `fundedAmount` minus rated cost and marked `estimated`. No windows ([L127-L167](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L127-L167), [L486-L509](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L486-L509)).

**Errors.** 401 is `Sign-in expired`; 403 on `:getBalance` means "not available to this key" and falls through to the estimate; 404 is an unknown account. Usage and balance have separate caches stamped with the account id ([L511-L626](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-fireworks#L511-L626)).

**Documentation.** `billingUsage` ([docs](https://docs.fireworks.ai/api-reference/get-billing-usage)), `usageCosts:query` ([docs](https://docs.fireworks.ai/api-reference/query-usage-costs.md)) and `billing/summary` ([docs](https://docs.fireworks.ai/api-reference/get-billing-summary)) are documented. I found no documentation of `:getBalance`, and Omarchy's own comment calls its response shape undocumented. The [README](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/README.md#L255-L271) says that as of August 2026 no console-issued key passes it.

## Synthetic

**What it calls.** `GET https://api.synthetic.new/v2/quotas` (`SYNTHETIC_API_BASE_URL` overrides it, through `trusted_endpoint`), `Authorization: Bearer`, `Accept`, `User-Agent: omarchy-agent-usage-synthetic/1.0`, timeout 10 s ([`bin/synthetic` L53](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-synthetic#L53), [L220-L247](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-synthetic#L220-L247)).

**Credentials.** `SYNTHETIC_API_KEY`, then `auth.json` of pi and omp (profiles last), then opencode ([L115-L155](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-synthetic#L115-L155)). `$ENV` references are resolved; `!command` entries are skipped. Read only.

**Figures.** From `rollingFiveHourLimit` (`remaining`, `max`, `limited`) as "Rolling (5h)" with no reset time; `weeklyTokenLimit.percentRemaining` as "Weekly credits", no reset time; `subscription` (`requests`, `limit`, `renewsAt`) only when neither of those parsed; `search.hourly` and `freeToolCalls` with `renewsAt`. No plan name ([L190-L217](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-synthetic#L190-L217)).

**Errors.** 401 or 403 is `Sign-in expired`; transport failure sets `retryAdvised`; kept limits go stale ([L220-L277](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-synthetic#L220-L277)).

**Documentation.** The endpoint is documented ([quotas page](https://dev.synthetic.new/docs/synthetic/quotas)), including that quota requests do not count against the limits. The one documented example shows only the `subscription` bucket. `rollingFiveHourLimit` and `weeklyTokenLimit` appear only in a third-party doc. A search snippet of Synthetic's rate-limits page said limits are weekly with continuous regeneration and no 5-hour limit, which would conflict with the "Rolling (5h)" meter. I did not open that page, so this is unverified.

## Hermes

No network and no credentials. It opens Hermes' `state.db` files read-only (`HERMES_HOME`, else `~/.hermes`, plus each `profiles/<name>/state.db`) and reads `sessions`, `session_model_usage` and `messages` (user rows are prompts), keeping the sessions that Nous Portal billed, judged from `billing_provider` and `billing_base_url` ([`bin/hermes` L56-L194](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-hermes#L56-L194)). There are no limits. The docstring says Hermes has no subscription of its own ([L5-L10](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-hermes#L5-L10)). That is Omarchy's claim and I did not check it against Nous Portal. The database location is described in the [Hermes developer guide](https://hermes-agent.nousresearch.com/docs/developer-guide/session-storage), but the column layout Omarchy reads is not an advertised interface *(inference)*.

## Mistral Vibe

No network and no credentials. It reads Vibe's session store (`<VIBE_HOME or ~/.vibe>/logs/session`): the Unified Harness folders under `unified/<id>/` and, for older releases, `session_*/meta.json`. It resolves each session's model against `config.toml` and keeps only sessions on Mistral's API. The plan name comes from Vibe's own `whoami_cache.json` and Omarchy never calls the whoami endpoint ([`bin/vibe` L127-L227](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-vibe#L127-L227), [L302-L466](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-vibe#L302-L466), [L589-L612](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-vibe#L589-L612)). There are no limits, since Mistral "publishes no usage limits" ([L684-L687](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-vibe#L684-L687)). That is Omarchy's claim, and I found no Mistral usage-limit API either *(inference)*. Mistral documents the [configuration and `VIBE_HOME`](https://docs.mistral.ai/vibe/code/cli/configuration), not the session-store layout.

## Qwen Code

No network and no credentials. It reads `projects/*/chats/*.jsonl` under the Qwen home (`QWEN_HOME`, `QWEN_RUNTIME_DIR`, `advanced.runtimeOutputDir`) for `qwen-code.api_response` and `qwen-code.api_error` telemetry lines and typed user lines. It reads `settings.json` and `.env` files only to find base URLs and decide whether Alibaba billed a reply ([`bin/qwen` L67-L255](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-qwen#L67-L255), [L317-L437](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-qwen#L317-L437)). There is no meter: Omarchy says Alibaba shows plan quotas only on a console page and documents no API ([L21-L24](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-qwen#L21-L24)). I did not verify that against Alibaba's docs. Qwen's [telemetry docs](https://qwenlm.github.io/qwen-code-docs/en/developers/development/telemetry/) describe OpenTelemetry output, a different thing from the transcripts Omarchy parses, so the transcript format is an undocumented internal *(inference)*.

## Local models

No network and no credentials. It counts work that ran on hardware the user owns: Codex rollouts on a self-hosted provider, pi, omp and opencode messages on a local runtime (Ollama, LM Studio, llama.cpp, vLLM and so on, or a name in `~/.config/omarchy/agents/local.json`), Claude Code and MiniMax Code routed to a self-hosted base URL, and the Hermes, Kimi, Qwen and Vibe stores through their `harness_rows("local")` ([`bin/local` L72-L114](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-local#L72-L114), [L189-L290](https://github.com/basecamp/omarchy/blob/v4.5.0/bin/omarchy-agent-usage-local#L189-L290)). It is the exact complement of the provider collectors, so nothing counts twice. It has no limits or balance, and it writes one small state file, `~/.local/state/omarchy/agents/local-codex-providers.json`, remembering each Codex `model_providers` base URL so that history stays classified after the config drops one ([`collectors.py` L2834-L2866](https://github.com/basecamp/omarchy/blob/v4.5.0/shell/plugins/agents/collectors.py#L2834-L2866)).

## Lessons for Joseph

- Prefer a documented source when one exists. Of the 23 agents, the documented ones are OpenCode, Ollama, OpenRouter, DeepSeek, Synthetic and the Fireworks billing calls, plus the Codex app-server method. Claude's status line is documented too, though Omarchy does not use it; Joseph does.
- Most subscription-limit endpoints are private and tied to the vendor's own CLI sign-in. Expect them to break without notice, and keep the HTTP code behind a small interface.
- Omarchy's habit of reading the CLI's own token and never refreshing it, except for Kimi, avoids two clients racing on a rotating refresh token. We should keep that rule.
- Cache the last good answer per credential, zero any window whose reset has passed, and show the age of stale figures. Treat a 429 differently from other failures.
- Separate "no plan", "signed out" and "token lapsed, the CLI will renew it". Omarchy shows all three differently, and each needs a different action from the user.
