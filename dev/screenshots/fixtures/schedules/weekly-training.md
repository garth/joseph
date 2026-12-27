---
id: weekly-training
when: "0 18 * * SUN"
tz: Europe/London
action: new-session
workspace: { type: repo, repo: training }
harness: claude-code
overlap: skip
missed: run-once
report: interrupt
---
Sum up this week's runs from the fitness log: distance, time and pace,
compared with last week, and suggest next week's plan.
