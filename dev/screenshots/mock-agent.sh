#!/usr/bin/env bash
# A mock Claude Code screen for the running task on the session page. It
# prints a made-up turn once and then waits, so the terminal has something
# to show without a real agent.
G=$'\e[32m'; D=$'\e[2m'; B=$'\e[1m'; C=$'\e[36m'; M=$'\e[35m'; R=$'\e[0m'; Y=$'\e[33m'
clear
cat <<T
${M}●${R} I'll start by reading the sketch and the current layout components.

${G}●${R} ${B}Read${R}(src/layouts/Base.astro)
  ${D}⎿  Read 48 lines${R}

${G}●${R} ${B}Write${R}(src/pages/pricing.astro)
  ${D}⎿  Wrote 112 lines to src/pages/pricing.astro${R}

${G}●${R} ${B}Write${R}(src/components/PlanCard.astro)
  ${D}⎿  Wrote 54 lines to src/components/PlanCard.astro${R}

${M}●${R} The grid and the plan cards are in. Now the monthly/annual toggle.

${G}●${R} ${B}Update${R}(src/components/BillingToggle.astro)
  ${D}⎿  Updated with 18 additions and 3 removals${R}

${G}●${R} ${B}Bash${R}(npm test)
  ${D}⎿  ${G}✓${R}${D} pricing page renders three plans (41 ms)
     ${G}✓${R}${D} toggle switches prices to annual (12 ms)
     ${G}✓${R}${D} annual prices show the 20% saving (9 ms)
     Tests: 3 passed, 3 total${R}

${G}●${R} ${B}joseph - report_progress${R}(message: "Toggle works and the tests pass…")
  ${D}⎿  Recorded${R}

${G}●${R} ${B}Bash${R}(npx playwright screenshot -s 390,844 :4321/pricing narrow.png)
  ${D}⎿  Captured narrow.png${R}

${M}●${R} On a narrow screen the cards stack, but the toggle overflows. Fixing the toggle's width.

${Y}✻${R} Editing BillingToggle.astro… ${D}(2m 14s · esc to interrupt)${R}

T
sleep infinity
