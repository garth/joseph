---
id: weekly-deps
when: "0 7 * * MON"
tz: Europe/London
action: new-session
workspace: { type: repo, repo: website }
harness: claude-code
overlap: skip
missed: run-once
report: digest
---
Check the website for outdated npm packages, apply patch updates, run the
tests, and open a pull request if they pass.
