#!/usr/bin/env bash
# Runs the JavaScript tests and fails when any was skipped. The browser tests
# skip themselves without playwright-core, a Chromium or deps/, which would
# otherwise look like a pass.
set -euo pipefail

node --test --test-reporter=spec assets/test/ | tee "${RUNNER_TEMP:-/tmp}/javascript.log"

if ! grep -qE '^ℹ skipped 0$' "${RUNNER_TEMP:-/tmp}/javascript.log"; then
  echo "Some JavaScript tests were skipped; see the reasons above." >&2
  exit 1
fi
