# Joseph

Joseph is a self-hosted system with one coordinating agent you talk to. The coordinator delegates all real work to separate worker sessions, tracks them, and reports back with summaries. It is agent-agnostic: any MCP-capable agent can act as coordinator, and any supported harness (Claude Code, Codex, Gemini CLI, …) can run as a worker.

The full design is in [docs/design-spec.md](docs/design-spec.md).

## Status

Pre-MVP. The repository currently holds the design spec and an unmodified Phoenix application skeleton. Nothing from the spec is implemented yet. Phase 1 (the core loop) is the current target:

- Session processes with an append-only event log and input queue in SQLite
- MCP server over stdio (task and worker-reporting tools)
- Claude Code adapter running in tmux inside a Nix-built Docker image
- Coordinator session with AGENTS.md delegation policy enforced by the server
- LiveView dashboard and session view with a multi-attach terminal
- NixOS module `services.joseph`

See [MVP scope and roadmap](docs/design-spec.md#mvp-scope-and-roadmap) for the later phases.

## How it fits together

- **Sessions** are the unit of everything. The coordinator conversation, each worker task and long-running sessions such as `ops` share one model: an append-only, numbered event stream plus an input queue, owned by the server.
- **Clients** (web app, phone, voice, agents over MCP) attach to sessions, replay from a sequence number and send input. They hold no state.
- **The coordinator** has no shell, file or browser tools. It can only start, message, inspect and cancel sessions, so all work is delegated. Its policy lives in an AGENTS.md whose YAML front matter the server enforces.
- **Workers** run in containers behind a small harness adapter and report back through the same MCP server.
- **Workspaces** (`repo`, `scratch`, `named`, `none`) are separate from sessions; outputs worth keeping go to the vault.

## Tech stack

Elixir/OTP and Phoenix: one GenServer per session, Phoenix.PubSub for fan-out, Phoenix.Presence for who is attached, Ecto with SQLite (WAL mode) for persistence, LiveView for the web UI, tmux for worker terminals. NixOS is the reference host.

## Development

Requirements: Elixir 1.15 or later with Erlang/OTP, and SQLite. tmux and Docker are needed once worker sessions exist.

```sh
mix setup          # fetch deps, create and migrate the database, build assets
mix phx.server     # start the app at http://localhost:4000
mix test           # run the tests
mix precommit      # compile with warnings as errors, format, test
```

The development database is `joseph_dev.db` in the project root and is ignored by git.

## Licence and contributions

Joseph is source-available under the [PolyForm Noncommercial 1.0.0](LICENSE.md) licence; see [NOTICE](NOTICE) for the copyright notice. Contributors sign a short [contributor licence agreement](CLA.md), checked on each pull request. [CONTRIBUTING.md](CONTRIBUTING.md) explains how.
