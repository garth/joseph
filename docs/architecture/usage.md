# Plan usage

Where the usage figures come from, the collector and the panel.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The research behind the sources is in [agent-usage-sources.md](../agent-usage-sources.md), and [harnesses.md](../harnesses.md#where-the-usage-figures-come-from) has the operator's view.

## Plan usage: `Joseph.Usage`

### Sources

`Joseph.Usage`: plan usage, phase 1 of the usage plan (it replaced PR #92).
One source for each window, never blended: `Joseph.Usage.ClaudeCode` (Claude's `five_hour` and `seven_day` from the status line: `Joseph.Harness.ClaudeCode` gives every agent a `statusLine` command that keeps only `rate_limits` with jq and writes `status-line.json`, 0600, in the session's runtime folder, which `Joseph.Paths.session_dir(:runtime, id)` makes 0700), `Joseph.Usage.ClaudeApi` (each model's limit, `model:<name>:<minutes>`, from Anthropic's undocumented `GET /api/oauth/usage` with Claude Code's access token from `.credentials.json` (in the sign-in's folder when `Joseph.Harness.ClaudeCode.login_dir/0` gives one), which must be a regular file or a link to one and is read with `Joseph.StrictJson`, as every reader of the shared file reads it, so that a name twice gives `not_json` and no figures: read only, never refreshed, held in a closure and never stored, logged or shown; a limit of an unknown length is passed over and the model's name is cut to 40 characters; `:req_options` in `config :joseph, :usage` is a `Req.Test` plug in tests), `Joseph.Usage.Codex` with `Joseph.Usage.Codex.AppServer` (one `codex app-server` opened at the first read and closed after `:app_server_idle` with no read, in a process group of its own through `bash` with `set -m`: the process that becomes Codex checks in `/proc` that it leads a group and writes the `joseph-pid` line before Codex starts, and only that group is ever signalled; with no `bash` on the path a read gives `{:error, :bash_not_found}`, and with no group Codex is not started and the read gives `{:error, :no_process_group}`, each logged; it stops with a `{:shutdown, _}` reason when Codex exits, does not answer or sends a line over `:max_line`, and `Joseph.Usage.Supervisor` starts it again, so restarts come at most once a poll; it starts Codex in `usage-codex` under the runtime location, checked by `Joseph.Paths.private_dir/1` (when the check fails Codex is not run, the read gives `{:error, {:unsafe_folder, reason}}` and the reason is logged), believes only the first `joseph-pid` line and takes only `result` or `error` answers to its own pending ids) and `Joseph.Usage.Copilot` (Copilot's monthly AI credits, window `monthly`, from `account.getQuota` and `account.getCurrentAuth` on the headless server, started for each read; source `quota_api`, asked when the collector's `:copilot` option is on, which `Joseph.Usage.Supervisor` sets when the `copilot` harness is registered).
The `opencode` harness has no source.

### The collector and what is recorded

`Joseph.Usage.Collector` ticks every minute and asks only for a reason: a harness is active while one of its sessions is starting or running and for `:active_within` (45 minutes) after one last changed (`Joseph.Usage.last_active/2`), and for an active harness it reads the status line each tick and asks the remote source (the endpoint, Codex or Copilot's headless server, each in a monitored process of its own) every `:claude_api_every`, `:codex_every` or `:copilot_every` (30 minutes).
`Joseph.Usage.refresh/2` (the panel opening, `get_usage`, which waits for it, and `Joseph.Usage.turn_failed/3` from the session server on a `rate_limit` or `usage_limit_exceeded` turn failure) asks at once whatever is active.
Nothing passes a floor, `:claude_api_floor` (15 minutes, the least allowed), `:codex_floor` and `:copilot_floor` (10, at least 5); `Joseph.Usage.setting/2` gives every timing.
With nothing active no remote call is made, and `current/1` marks the windows `idle` ("no recent activity" in the panel).
The time of each request and the end of its floor are written to `polled_at` and `not_before` on the harness row before it is made (`Joseph.Usage.put_polled/4`; a longer Retry-After moves `not_before`), so a restart never asks sooner; tests call `Collector.tick/2` with a time of their choosing.
It prunes `usage_samples` older than 30 days; recording is wrapped so that a database error is logged by name and never crashes the collector.
The status line command touches an unchanged file, so its time is when Claude Code last gave the figures.
`Joseph.Usage.record/1` keeps the newest reading of each window in `usage_windows`, and in `usage_samples` each change and an unchanged figure at most every five minutes, with the harness's `account` and `generation`; a reading that names another account or plan than `usage_harnesses` holds clears that harness's windows and bumps the generation, and the change is dated from `:account_since` (the credentials file's time) so that a status line the new account wrote first is kept.
A source's error is kept by source on the harness row, and its windows then show as stale; no jq gives a `no_jq` annotation and no credentials a neutral `not_signed_in` one.
`Joseph.Usage.full_until/3` gives the latest reset of a harness's windows that are used up (100 percent, reset still to come) and that count for a model, which is what `Joseph.Tasks.Resets` goes by ([sessions.md](sessions.md)).

### The panel

`JosephWeb.UsageComponent` is the usage button and panel in the header, a LiveComponent that `Layouts.app/1` renders, with its panel in a `<.portal>` to `body` and an `on_mount/4` in the `:device` live_session that subscribes to `:usage_changed` and opens it for `?usage=1` (where `JosephWeb.RetiredPageController` sends `/usage`); it reads the figures only while open, and the `UsagePanel` hook (`assets/js/usage_panel.js`) places it and moves the focus.
LiveViewTest cannot query inside a portal, so `test/joseph_web/live/usage_panel_test.exs` renders `#usage-portal` and unwraps its `<template>`.
`get_usage` gives Joseph the same rows.
`JOSEPH_USAGE=0` turns it all off, and tests set `interval: nil` and call the collector's functions.
