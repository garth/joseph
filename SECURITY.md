# Security policy

Joseph is pre-MVP. The project reviews its own security, and nobody independent has audited it. It runs agents with the rights of the account the server runs as, so anyone who can log in to the web app can run commands on the machine. Keep it on a private network.

## Reporting a vulnerability

Please report a security fault privately, through GitHub: open the repository's Security tab and choose "Report a vulnerability" ([GitHub's guide](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)). Do not describe it in a public issue, a pull request or a commit message.

Include what you can of:

- the part affected (the server, the web app, the MCP tools, the NixOS module or the Android app) and the commit you looked at,
- what someone could do with it, and what they need first, such as a login or a task of their own,
- the steps to reproduce it. Use made-up secrets, never real ones.

You should get an answer within a few days. There is no fixed timetable for publishing a fault while the project is this young; we will agree one with you.

Fixes go to `master`, and there are no older versions to support.

## Scope

Everything in this repository is in scope. A fault in Claude Code, Codex, GitHub Copilot CLI, OpenCode or another program Joseph runs belongs with that project, unless the way Joseph runs it causes the fault.

A task's agent running as the server's user is a known limit of the design and needs no report. A way for someone without a login to reach an agent, or for text that an agent reads to get past a rule the server enforces, does.
