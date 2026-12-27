#!/usr/bin/env bash
# Runs the JavaScript tests and fails when one failed, when any was skipped
# or when none ran. The browser tests skip themselves without
# playwright-core, a browser or deps/, and a folder with no tests in it
# fails nothing, both of which would otherwise look like a pass.
# Usage: .github/javascript-tests.sh [folder, by default assets/test/]
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
summary=$(mktemp)
trap 'rm -f "$summary"' EXIT

# The log is for people. The counts come from the runner itself, through
# a reporter of their own, so a line that a test prints is not taken for
# them.
status=0
node --test \
  --test-reporter=spec --test-reporter-destination=stdout \
  --test-reporter="$here/javascript-summary.mjs" --test-reporter-destination="$summary" \
  "${1:-assets/test/}" || status=$?

if [ "$status" -ne 0 ]; then
  echo "The JavaScript tests failed." >&2
  exit "$status"
fi

node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const lines = readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean);
  const counts = lines.length === 1 ? JSON.parse(lines[0]) : {};
  const whole = (n) => Number.isInteger(n) && n >= 0;
  const fail = (why) => { console.error(why); process.exit(1); };
  if (!["passed", "failed", "cancelled", "skipped", "todo"].every((key) => whole(counts[key])))
    fail("The JavaScript tests gave no counts to check.");
  if (counts.success !== true || counts.failed > 0 || counts.cancelled > 0)
    fail("The JavaScript tests failed.");
  if (counts.skipped > 0)
    fail(`JavaScript tests skipped: ${counts.skipped}. The reasons are above.`);
  if (counts.passed < 1) fail("No JavaScript test ran.");
  console.log(`JavaScript tests passed: ${counts.passed}. None was skipped.`);
' "$summary"
