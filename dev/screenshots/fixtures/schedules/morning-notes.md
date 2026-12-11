---
id: morning-notes
when: "30 7 * * MON-FRI"
tz: Europe/London
action: new-session
workspace: { type: repo, repo: notes }
harness: claude-code
overlap: skip
missed: skip
report: silent-unless-attention
---
Make today's page in the notes from the template, and carry over any open
to-dos from yesterday.
